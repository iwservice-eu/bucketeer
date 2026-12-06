import BucketeerCore
import Foundation

// MARK: - Host-supplied connections

/// What the engine needs to talk to one account: the S3 client (control requests: listings, multipart
/// bookkeeping, deletes) and a session configuration for streamed transfers (proxy for the SSH tunnel,
/// timeouts). `sessionDelegate` receives authentication challenges (certificate pinning).
public struct TransferConnection: @unchecked Sendable {
    public var client: S3Client
    public var sessionConfiguration: URLSessionConfiguration
    public var sessionDelegate: (any URLSessionDelegate & Sendable)?

    public init(client: S3Client, sessionConfiguration: URLSessionConfiguration = .ephemeral,
                sessionDelegate: (any URLSessionDelegate & Sendable)? = nil) {
        self.client = client
        self.sessionConfiguration = sessionConfiguration
        self.sessionDelegate = sessionDelegate
    }
}

/// Supplies account-specific connections. Errors thrown here (or by the client's credentials provider)
/// that the engine doesn't recognise put the account's jobs into `needsSignIn`.
public protocol TransferClientProvider: Sendable {
    func connection(for accountID: String) async throws -> TransferConnection
    /// Return true when `error` means the user must sign in again (SSO expired, assume-role failed…).
    /// The default treats every error type unknown to the engine as a sign-in problem.
    func requiresSignIn(_ error: any Error) -> Bool
}

extension TransferClientProvider {
    public func requiresSignIn(_ error: any Error) -> Bool { ErrorClassifier.isForeign(error) }
}

/// Host callbacks. All have sensible defaults so tests and simple hosts can omit them.
public struct TransferCallbacks: Sendable {
    /// Turns a persisted location into a usable URL (security-scoped bookmark). Throwing → `needsAccess`.
    public var resolveLocation: @Sendable (LocalLocation, LocalAccessPurpose) async throws -> LocalAccessGrant
    /// Asked when the destination exists and the policy is `.ask`.
    public var resolveConflict: @Sendable (TransferConflict) async -> ConflictDecision
    /// Asked when a job exceeds the large-operation threshold. Return false to cancel the job.
    public var confirmLargeOperation: @Sendable (LargeOperationPrompt) async -> Bool

    public init(
        resolveLocation: @escaping @Sendable (LocalLocation, LocalAccessPurpose) async throws -> LocalAccessGrant = { location, _ in
            LocalAccessGrant(url: location.url)
        },
        resolveConflict: @escaping @Sendable (TransferConflict) async -> ConflictDecision = { _ in ConflictDecision(.keepBoth) },
        confirmLargeOperation: @escaping @Sendable (LargeOperationPrompt) async -> Bool = { _ in true }
    ) {
        self.resolveLocation = resolveLocation
        self.resolveConflict = resolveConflict
        self.confirmLargeOperation = confirmLargeOperation
    }
}

// MARK: - Error classification

enum ErrorDisposition: Equatable {
    case transient
    case permanent
    case cancelled
    case signIn
    case needsAccess
    case localFileChanged
}

enum ErrorClassifier {
    static let transientCodes: Set<String> = [
        "SlowDown", "RequestTimeout", "InternalError", "ServiceUnavailable", "Throttling", "ThrottlingException",
        "RequestTimeTooSkewed", "OperationAborted", "XMinioServerNotInitialized", "XMinioReadQuorum", "XMinioWriteQuorum",
        "IncompleteBody", "BadDigest",
    ]
    static let signInCodes: Set<String> = ["ExpiredToken", "TokenRefreshRequired", "InvalidToken"]

    /// Errors not produced by Foundation, the core client or the engine (e.g. credential providers).
    static func isForeign(_ error: any Error) -> Bool {
        if error is S3ServiceError || error is S3ClientError || error is TransferError || error is CancellationError
            || error is URLError || error is CocoaError || error is POSIXError || error is DecodingError || error is EncodingError {
            return false
        }
        let domain = (error as NSError).domain
        return ![NSCocoaErrorDomain, NSPOSIXErrorDomain, NSURLErrorDomain, NSOSStatusErrorDomain].contains(domain)
    }

    static func classify(_ error: any Error, provider: (any TransferClientProvider)?) -> ErrorDisposition {
        if error is CancellationError { return .cancelled }
        if let service = error as? S3ServiceError {
            if signInCodes.contains(service.code) { return .signIn }
            if service.statusCode >= 500 || service.statusCode == 429 || transientCodes.contains(service.code) { return .transient }
            return .permanent
        }
        if let client = error as? S3ClientError {
            switch client {
            case .transport(let text): return text.lowercased().contains("cancel") ? .cancelled : .transient
            case .network(let code, _): return code == .cancelled ? .cancelled : .transient
            case .invalidResponse: return .transient
            }
        }
        if let transfer = error as? TransferError {
            switch transfer {
            case .checksumMismatch, .sizeMismatch, .missingETag, .sourceChanged: return .transient
            case .localFileChanged: return .localFileChanged
            case .noAccess: return .needsAccess
            case .stopped: return .cancelled
            case .localFileMissing, .objectTooLarge, .invalidKey: return .permanent
            }
        }
        if let url = error as? URLError {
            switch url.code {
            case .cancelled: return .cancelled
            case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
                 .serverCertificateHasUnknownRoot, .clientCertificateRejected, .clientCertificateRequired,
                 .badURL, .unsupportedURL, .userAuthenticationRequired, .appTransportSecurityRequiresSecureConnection:
                return .permanent
            default: return .transient
            }
        }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain {
            switch ns.code {
            case NSFileReadNoPermissionError, NSFileWriteNoPermissionError, NSFileWriteVolumeReadOnlyError: return .needsAccess
            default: return .permanent
            }
        }
        if ns.domain == NSPOSIXErrorDomain {
            return [Int(EPERM), Int(EACCES), Int(EROFS)].contains(ns.code) ? .needsAccess : .permanent
        }
        if let provider, provider.requiresSignIn(error) { return .signIn }
        return isForeign(error) ? .signIn : .permanent
    }

    static func isSlowDown(_ error: any Error) -> Bool {
        (error as? S3ServiceError).map { $0.code == "SlowDown" || $0.statusCode == 503 || $0.statusCode == 429 } ?? false
    }

    /// The server rejected the job's encryption / storage class settings (spec 6.7).
    static func isOptionsRejection(_ error: any Error) -> Bool {
        guard let service = error as? S3ServiceError else { return false }
        return service.code.hasPrefix("KMS.") || ["InvalidArgument", "NotImplemented", "InvalidStorageClass",
                                                   "InvalidEncryptionAlgorithmError", "KMS.NotFoundException"].contains(service.code)
            || (service.code == "AccessDenied" && service.message.localizedCaseInsensitiveContains("kms"))
    }
}

/// Runs `operation`, retrying transient failures with exponential backoff and jitter.
struct RetryPolicy: Sendable {
    var maxRetries: Int
    var baseDelay: TimeInterval
    var provider: (any TransferClientProvider)?

    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch {
                let disposition = ErrorClassifier.classify(error, provider: provider)
                guard disposition == .transient, attempt < maxRetries else { throw error }
                attempt += 1
                var delay = baseDelay * pow(2, Double(attempt - 1)) * Double.random(in: 0.8...1.2)
                if ErrorClassifier.isSlowDown(error) { delay *= 2 }
                try await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            }
        }
    }
}

// MARK: - Part sizing

public enum PartSizing {
    public static let defaultPartSize: Int64 = 8 * 1024 * 1024
    /// Largest object S3 accepts.
    public static let maximumObjectSize: Int64 = 5 * 1024 * 1024 * 1024 * 1024
    /// Server-side copies use bigger parts (no data passes through the Mac).
    public static let copyPartSize: Int64 = 512 * 1024 * 1024

    /// Part size for an object of `size` bytes: at least `preferred` (or 8 MiB), at least 5 MiB, at most 5 GiB,
    /// and large enough to stay within 10,000 parts. Rounded up to whole MiB.
    public static func partSize(for size: Int64, preferred: Int64? = nil) throws -> Int64 {
        guard size <= maximumObjectSize else { throw TransferError.objectTooLarge(size) }
        let mib: Int64 = 1024 * 1024
        let needed = (size + Int64(S3Client.maximumPartCount) - 1) / Int64(S3Client.maximumPartCount)
        var part = max(preferred ?? defaultPartSize, S3Client.minimumPartSize, needed)
        part = (part + mib - 1) / mib * mib
        return min(part, S3Client.maximumPartSize)
    }

    public static func partCount(for size: Int64, partSize: Int64) -> Int {
        guard size > 0 else { return 1 }
        return Int((size + partSize - 1) / partSize)
    }

    /// Byte range of a 1-based part.
    static func range(part: Int, partSize: Int64, totalSize: Int64) -> Range<Int64> {
        let start = Int64(part - 1) * partSize
        return start..<min(start + partSize, totalSize)
    }
}

// MARK: - Concurrency helpers

/// A counting semaphore whose `acquire` honours task cancellation. Capacity can change at runtime.
actor AsyncSemaphore {
    private var capacity: Int
    private var inUse = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    init(_ capacity: Int) { self.capacity = max(1, capacity) }

    func setCapacity(_ value: Int) {
        capacity = max(1, value)
        wakeWaiters()
    }

    func acquire() async throws {
        try Task.checkCancellation()
        if inUse < capacity && waiters.isEmpty {
            inUse += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func release() {
        inUse = max(0, inUse - 1)
        wakeWaiters()
    }

    private func wakeWaiters() {
        while inUse < capacity, !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            inUse += 1
            waiter.continuation.resume()
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }
}

/// Token bucket for speed limits. Thread-safe and synchronous so URLSession delegate callbacks can use it.
final class TokenBucket: @unchecked Sendable {
    private let lock = NSLock()
    private var rate: Double?
    private var tokens: Double = 0
    private var last = Date()

    init(bytesPerSecond: Int64?) { setRate(bytesPerSecond) }

    func setRate(_ bytesPerSecond: Int64?) {
        lock.withLock {
            rate = bytesPerSecond.map { Double(max(1, $0)) }
            tokens = rate ?? 0
            last = Date()
        }
    }

    var isLimited: Bool { lock.withLock { rate != nil } }

    /// Takes `bytes` tokens and returns how long the caller should pause (0 = no pause).
    func consume(_ bytes: Int64) -> TimeInterval {
        lock.withLock {
            guard let rate else { return 0 }
            let now = Date()
            tokens = min(rate, tokens + now.timeIntervalSince(last) * rate)
            last = now
            tokens -= Double(bytes)
            return tokens >= 0 ? 0 : -tokens / rate
        }
    }
}

/// Bytes-per-second over a sliding window.
struct SpeedMeter: Sendable {
    private var samples: [(time: Date, bytes: Int64)] = []
    var window: TimeInterval = 5

    mutating func add(bytes: Int64, at time: Date = Date()) {
        if let last = samples.last, bytes < last.bytes { samples.removeAll() }
        samples.append((time, bytes))
        while let first = samples.first, time.timeIntervalSince(first.time) > window, samples.count > 2 { samples.removeFirst() }
    }

    mutating func reset() { samples.removeAll() }

    var bytesPerSecond: Double {
        guard let first = samples.first, let last = samples.last else { return 0 }
        let dt = last.time.timeIntervalSince(first.time)
        guard dt > 0.2 else { return 0 }
        return Double(last.bytes - first.bytes) / dt
    }
}
