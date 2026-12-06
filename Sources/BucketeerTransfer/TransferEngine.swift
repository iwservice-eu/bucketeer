import BucketeerCore
import Foundation

/// Bytes in flight (not yet committed to an item record) per job, readable without hopping onto the actor.
///
/// In-flight bytes are provisional: they count what was handed to the network, which on a fast link can run far
/// ahead of what the server has received (socket buffers). A slot with a known `capacity` (the part or object size)
/// therefore never counts more than `provisionalShare` of it — a part only counts in full once the server
/// acknowledged it and its size was committed to the item record (`commit`).
final class InFlightBoard: @unchecked Sendable {
    static let provisionalShare = 0.9
    private struct Slot {
        var bytes: Int64 = 0
        var capacity: Int64?
        var counted: Int64 {
            guard let capacity else { return max(0, bytes) }
            return max(0, min(bytes, Int64(Double(capacity) * InFlightBoard.provisionalShare)))
        }
    }
    private let lock = NSLock()
    private var slots: [UUID: [String: Slot]] = [:]

    /// Starts (or restarts) a slot that will carry at most `capacity` bytes.
    func begin(job: UUID, slot: String, capacity: Int64?) {
        lock.withLock { slots[job, default: [:]][slot] = Slot(capacity: capacity) }
    }

    func add(job: UUID, slot: String, _ delta: Int64) {
        lock.withLock { slots[job, default: [:]][slot, default: Slot()].bytes += delta }
    }

    /// Resets the bytes of a slot (a retry starts over) but keeps its capacity.
    func reset(job: UUID, slot: String) {
        lock.withLock { slots[job]?[slot]?.bytes = 0 }
    }

    func clear(job: UUID, slot: String) {
        lock.withLock { _ = slots[job]?.removeValue(forKey: slot) }
    }

    func clear(job: UUID) {
        lock.withLock { _ = slots.removeValue(forKey: job) }
    }

    func total(job: UUID) -> Int64 {
        lock.withLock { slots[job]?.values.reduce(0) { $0 + $1.counted } ?? 0 }
    }
}

/// Everything a worker needs for one run of a job. Immutable and `Sendable`.
struct JobContext: Sendable {
    let engine: TransferEngine
    let jobID: UUID
    let kind: TransferJobKind
    let accountID: String
    let spec: TransferJobSpec
    let client: S3Client
    let session: TransferSession
    let config: TransferConfiguration
    let retry: RetryPolicy
    let callbacks: TransferCallbacks
    let uploadLimiter: TokenBucket
    let downloadLimiter: TokenBucket
    let board: InFlightBoard
}

/// The transfer engine: a queue of jobs (upload, download, copy/move, delete, open), each expanded into items,
/// executed with bounded concurrency, persisted in a journal and observable through snapshots.
public actor TransferEngine {
    struct Runtime {
        var runner: Task<Void, Never>?
        var generation = 0
        var speed = SpeedMeter()
        var underlyingError: (any Error)?
        var awaitingDecision = 0
        var preparedItems = 0
        var itemIndex: [UUID: Int] = [:]
        var grants: [String: LocalAccessGrant] = [:]
        var grantFailures: [String: any Error] = [:]
        var conflictGate = AsyncSemaphore(1)
        var cachedSnapshot: TransferJobSnapshot?
        var dirty = true
    }

    struct Job {
        var record: TransferJobRecord
        var runtime = Runtime()
    }

    public private(set) var configuration: TransferConfiguration
    let provider: any TransferClientProvider
    let callbacks: TransferCallbacks
    let journal: TransferJournal
    let journalDirectory: URL?
    let fileSlots: AsyncSemaphore
    let uploadLimiter: TokenBucket
    let downloadLimiter: TokenBucket
    let board = InFlightBoard()

    var jobs: [UUID: Job] = [:]
    var order: [UUID] = []
    private var connections: [String: Task<(TransferConnection, TransferSession), any Error>] = [:]
    private var subscribers: [UUID: AsyncStream<TransferSnapshot>.Continuation] = [:]
    private var ticker: Task<Void, Never>?
    private var changed = false
    private var waiters: [UUID: [CheckedContinuation<TransferJobSnapshot?, Never>]] = [:]
    private var lastPrune = Date.distantPast

    /// - Parameters:
    ///   - journalDirectory: where job records are kept (e.g. `Application Support/Bucketeer/transfers`); `nil` = no persistence.
    ///   - provider: supplies S3 clients and session configurations per account.
    public init(configuration: TransferConfiguration = TransferConfiguration(), journalDirectory: URL?,
                provider: any TransferClientProvider, callbacks: TransferCallbacks = TransferCallbacks()) {
        self.configuration = configuration
        self.provider = provider
        self.callbacks = callbacks
        self.journalDirectory = journalDirectory
        journal = TransferJournal(directory: journalDirectory)
        fileSlots = AsyncSemaphore(configuration.maxConcurrentFiles)
        uploadLimiter = TokenBucket(bytesPerSecond: configuration.uploadSpeedLimit)
        downloadLimiter = TokenBucket(bytesPerSecond: configuration.downloadSpeedLimit)
    }

    // MARK: - Configuration

    public func updateConfiguration(_ new: TransferConfiguration) async {
        configuration = new
        await fileSlots.setCapacity(new.maxConcurrentFiles)
        uploadLimiter.setRate(new.uploadSpeedLimit)
        downloadLimiter.setRate(new.downloadSpeedLimit)
        pruneHistory(force: true)
        markChanged()
    }

    /// Drops the cached connection for an account (credentials changed, tunnel restarted…).
    public func invalidateConnection(accountID: String) {
        if let task = connections.removeValue(forKey: accountID) {
            Task { (try? await task.value)?.1.invalidate() }
        }
    }

    // MARK: - Restoring

    /// Loads the journal. Unfinished jobs come back as `interrupted` (not started); returns their count.
    @discardableResult
    public func restore() async -> Int {
        guard let journalDirectory else { return 0 }
        let records = TransferJournal.loadAll(from: journalDirectory).sorted { $0.createdAt < $1.createdAt }
        var interrupted = 0
        for var record in records where jobs[record.id] == nil {
            if record.state.isFinished {
                if let retention = configuration.historyRetention,
                   Date().timeIntervalSince(record.finishedAt ?? record.createdAt) > retention {
                    await journal.remove(record.id)
                    continue
                }
            } else if record.state != .paused {
                record.state = .interrupted
                interrupted += 1
            }
            for index in record.items.indices where record.items[index].state == .running {
                record.items[index].state = .queued
            }
            insert(record)
            await persist(record.id, immediately: true)
        }
        markChanged()
        return interrupted
    }

    // MARK: - Creating jobs

    /// Uploads files and folders to `bucket/prefix` (folders keep their structure under their own name).
    @discardableResult
    public func upload(_ sources: [LocalLocation], toBucket bucket: String, prefix: String = "", accountID: String,
                       options: UploadOptions = UploadOptions(), conflictPolicy: ConflictPolicy? = nil) async -> UUID {
        let names = sources.map { $0.url.lastPathComponent }
        let title = sources.count == 1 ? "Uploading “\(names[0])”" : "Uploading \(sources.count) items"
        return await addJob(kind: .upload, accountID: accountID, title: title,
                            spec: .upload(UploadSpec(sources: sources, bucket: bucket, prefix: prefix, options: options)),
                            conflictPolicy: conflictPolicy)
    }

    /// Downloads objects and prefixes into a local folder. Prefixes become folders named after their last component.
    @discardableResult
    public func download(_ entries: [RemoteEntry], fromBucket bucket: String, accountID: String,
                         to destination: LocalLocation, conflictPolicy: ConflictPolicy? = nil) async -> UUID {
        let title = entries.count == 1 ? "Downloading “\(RemotePaths.lastComponent(of: entries[0].key).nilIfEmpty ?? bucket)”"
                                       : "Downloading \(entries.count) items"
        return await addJob(kind: .download, accountID: accountID, title: title,
                            spec: .download(DownloadSpec(bucket: bucket, entries: entries, destination: destination, isCache: false)),
                            conflictPolicy: conflictPolicy)
    }

    /// Server-side copy (or move) within one account. See `CopyEntry` for how destinations map.
    @discardableResult
    public func copy(_ entries: [CopyEntry], fromBucket sourceBucket: String, toBucket destinationBucket: String,
                     accountID: String, move: Bool = false, conflictPolicy: ConflictPolicy? = nil) async -> UUID {
        let verb = move ? "Moving" : "Copying"
        let title = entries.count == 1 ? "\(verb) “\(RemotePaths.lastComponent(of: entries[0].source.key))”"
                                       : "\(verb) \(entries.count) items"
        return await addJob(kind: move ? .move : .copy, accountID: accountID, title: title,
                            spec: .copy(CopySpec(sourceBucket: sourceBucket, destinationBucket: destinationBucket,
                                                 entries: entries, isMove: move)),
                            conflictPolicy: conflictPolicy)
    }

    /// Renames an object (`newKey`) or a folder (both prefixes ending with `/`): copy, then delete.
    @discardableResult
    public func rename(bucket: String, from oldKey: String, to newKey: String, accountID: String) async -> UUID {
        let entry = CopyEntry(source: RemoteEntry(key: oldKey, isPrefix: oldKey.hasSuffix("/")), destination: newKey)
        return await copy([entry], fromBucket: bucket, toBucket: bucket, accountID: accountID, move: true, conflictPolicy: .ask)
    }

    /// Deletes objects, specific versions and (recursively) prefixes with batched `DeleteObjects`.
    @discardableResult
    public func delete(_ entries: [RemoteEntry], fromBucket bucket: String, accountID: String,
                       allVersions: Bool = false) async -> UUID {
        let title = entries.count == 1 ? "Deleting “\(RemotePaths.lastComponent(of: entries[0].key))”"
                                       : "Deleting \(entries.count) items"
        return await addJob(kind: .delete, accountID: accountID, title: title,
                            spec: .delete(DeleteSpec(bucket: bucket, entries: entries, allVersions: allVersions)),
                            conflictPolicy: nil)
    }

    /// Downloads an object into the cache (reusing it when the ETag is unchanged) and returns its local URL.
    /// The download shows up as a job of kind `.open`.
    public func downloadToCache(bucket: String, key: String, versionID: String? = nil, accountID: String) async throws -> URL {
        let (connection, _) = try await connection(for: accountID)
        let retry = RetryPolicy(maxRetries: configuration.maxRetries, baseDelay: configuration.retryBaseDelay, provider: provider)
        let head = try await retry.run { try await connection.client.headObject(bucket: bucket, key: key, versionID: versionID) }
        let identity = "\(accountID)\n\(bucket)\n\(key)\n\(versionID ?? "")"
        let folder = configuration.effectiveCacheDirectory.appendingPathComponent(SHA256Hex.short(identity), isDirectory: true)
        let name = RemotePaths.safeLocalComponents(RemotePaths.lastComponent(of: key)).last ?? "file"
        let fileURL = folder.appendingPathComponent(name)
        let sidecar = folder.appendingPathComponent(".etag")
        if let cached = try? String(contentsOf: sidecar, encoding: .utf8), cached == head.eTag,
           FileManager.default.fileExists(atPath: fileURL.path) {
            return fileURL
        }
        try? FileManager.default.removeItem(at: sidecar)
        let id = await addJob(kind: .open, accountID: accountID, title: "Opening “\(name)”",
                              spec: .download(DownloadSpec(bucket: bucket, entries: [.object(key, versionID: versionID)],
                                                           destination: LocalLocation(url: folder), isCache: true)),
                              conflictPolicy: .replace)
        let result = await waitUntilSettled(id)
        guard let result, result.state == .completed, result.failedItems == 0,
              let item = jobs[id]?.record.items.first, item.state == .completed else {
            let items = jobs[id]?.record.items ?? []
            if let error = jobs[id]?.runtime.underlyingError { throw error }
            if let info = items.first?.error ?? result?.error { throw info.serviceError ?? TransferCacheError(info: info) }
            throw TransferError.stopped
        }
        if let eTag = item.eTag ?? head.eTag { try? eTag.write(to: sidecar, atomically: true, encoding: .utf8) }
        return fileURL
    }

    private func addJob(kind: TransferJobKind, accountID: String, title: String, spec: TransferJobSpec,
                        conflictPolicy: ConflictPolicy?) async -> UUID {
        let record = TransferJobRecord(id: UUID(), kind: kind, accountID: accountID, title: title, spec: spec,
                                       state: .queued, createdAt: Date(), expanded: false,
                                       largeOperationConfirmed: kind == .open, conflictPolicy: conflictPolicy, items: [])
        insert(record)
        await persist(record.id, immediately: true)
        if configuration.autoStartNewJobs { startRunner(record.id) }
        markChanged()
        return record.id
    }

    private func insert(_ record: TransferJobRecord) {
        var job = Job(record: record)
        job.runtime.itemIndex = Dictionary(uniqueKeysWithValues: record.items.enumerated().map { ($1.id, $0) })
        jobs[record.id] = job
        order.append(record.id)
    }

    // MARK: - Controls

    public func pause(_ id: UUID) async {
        guard let state = jobs[id]?.record.state, [.queued, .preparing, .running, .interrupted].contains(state) else { return }
        stopRunner(id)
        mutate(id) { $0.state = .paused; $0.pauseReason = .user }
        await persist(id, immediately: true)
        notifyWaiters(id)
    }

    /// Resumes a paused / interrupted job, or one waiting for access or sign-in.
    public func resume(_ id: UUID) async {
        guard let job = jobs[id] else { return }
        let resumable: [TransferJobState] = [.queued, .paused, .interrupted, .needsAccess, .needsSignIn]
        guard resumable.contains(job.record.state) else { return }
        if job.record.state == .needsSignIn { invalidateConnection(accountID: job.record.accountID) }
        mutate(id) { record in
            record.state = .queued
            record.pauseReason = nil
            record.error = nil
            for index in record.items.indices where record.items[index].state == .needsAccess || record.items[index].state == .running {
                record.items[index].state = .queued
                record.items[index].error = nil
            }
        }
        jobs[id]?.runtime.underlyingError = nil
        jobs[id]?.runtime.grantFailures = [:]
        await persist(id, immediately: true)
        startRunner(id)
    }

    /// Stops a job. Unfinished multipart uploads are aborted and partial downloads removed.
    public func cancel(_ id: UUID) async {
        guard let job = jobs[id], !job.record.state.isFinished else { return }
        let runner = job.runtime.runner
        stopRunner(id)
        mutate(id) { record in
            record.state = .cancelled
            record.finishedAt = Date()
            for index in record.items.indices where !record.items[index].state.isDone || record.items[index].state == .running {
                record.items[index].state = .cancelled
            }
        }
        await persist(id, immediately: true)
        notifyWaiters(id)
        Task {
            await runner?.value
            await self.cleanUpCancelled(id)
        }
    }

    public func pauseAll() async {
        for id in order { await pause(id) }
    }

    /// Resumes everything that doesn't need a decision (spec 6.8 “Resume All”).
    public func resumeAll() async {
        for id in order where [.paused, .interrupted, .queued].contains(jobs[id]?.record.state) { await resume(id) }
    }

    public func cancelAll() async {
        for id in order { await cancel(id) }
    }

    /// Resumes the account's jobs waiting for sign-in (after the user signed in again).
    public func retrySignIn(accountID: String) async {
        invalidateConnection(accountID: accountID)
        for id in order where jobs[id]?.record.accountID == accountID && jobs[id]?.record.state == .needsSignIn {
            await resume(id)
        }
    }

    /// Re-queues failed items of a finished job (“Retry Failed”).
    public func retryFailed(_ id: UUID) async {
        guard let job = jobs[id], job.record.state.isFinished || job.record.state == .needsAccess else { return }
        mutate(id) { record in
            for index in record.items.indices where [.failed, .cancelled, .needsAccess].contains(record.items[index].state) {
                record.items[index].state = .queued
                record.items[index].error = nil
            }
            record.state = .queued
            record.error = nil
            record.finishedAt = nil
        }
        await persist(id, immediately: true)
        startRunner(id)
    }

    /// Starts items over whose local file changed (or all given items): aborts their multipart upload,
    /// forgets progress and the recorded file size/date.
    public func startOver(_ id: UUID, itemIDs: [UUID]? = nil) async {
        guard let job = jobs[id] else { return }
        let targets = itemIDs.map(Set.init) ?? Set(job.record.items.filter { $0.state == .localFileChanged }.map(\.id))
        var aborts: [(String, String, String)] = []
        let bucket: String? = switch job.record.spec {
        case .upload(let spec): spec.bucket
        case .copy(let spec): spec.destinationBucket
        default: nil
        }
        mutate(id) { record in
            for index in record.items.indices where targets.contains(record.items[index].id) {
                if let multipart = record.items[index].multipart, let bucket, let key = record.items[index].destinationKey {
                    aborts.append((bucket, key, multipart.uploadID))
                }
                record.items[index].multipart = nil
                record.items[index].localFileSize = nil
                record.items[index].localModificationDate = nil
                record.items[index].transferredBytes = 0
                record.items[index].state = .queued
                record.items[index].error = nil
                record.items[index].note = nil
            }
            if record.state.isFinished || record.state == .needsAccess { record.state = .queued; record.finishedAt = nil }
        }
        await persist(id, immediately: true)
        if !aborts.isEmpty, let (connection, _) = try? await connection(for: job.record.accountID) {
            for (bucket, key, uploadID) in aborts {
                try? await connection.client.abortMultipartUpload(bucket: bucket, key: key, uploadID: uploadID)
            }
        }
        if jobs[id]?.record.state == .queued { startRunner(id) }
    }

    /// “Choose Another Folder…” for a download job, or “Locate…” for an upload source (`sourceIndex`).
    public func relocate(_ id: UUID, to location: LocalLocation, sourceIndex: Int? = nil) async {
        guard let job = jobs[id] else { return }
        mutate(id) { record in
            switch record.spec {
            case .download(var spec):
                spec.destination = location
                record.spec = .download(spec)
                for index in record.items.indices where record.items[index].state != .completed {
                    record.items[index].partialRelativePath = nil
                    record.items[index].transferredBytes = 0
                    record.items[index].conflictResolved = false
                }
            case .upload(var spec):
                guard let sourceIndex, spec.sources.indices.contains(sourceIndex) else { return }
                spec.sources[sourceIndex] = location
                record.spec = .upload(spec)
            default:
                break
            }
        }
        jobs[id]?.runtime.grants.removeAll()
        jobs[id]?.runtime.grantFailures.removeAll()
        releaseGrants(job.runtime.grants)
        await persist(id, immediately: true)
    }

    /// Changes upload options of a job paused because the server rejected them (“Change Options…”).
    public func updateUploadOptions(_ id: UUID, options: UploadOptions) async {
        mutate(id) { record in
            guard case .upload(var spec) = record.spec else { return }
            spec.options = options
            record.spec = .upload(spec)
        }
        await persist(id, immediately: true)
    }

    /// Removes a finished (or cancelled) job from the list and the journal.
    public func remove(_ id: UUID) async {
        guard let job = jobs[id] else { return }
        if !job.record.state.isFinished { await cancel(id) }
        jobs[id] = nil
        order.removeAll { $0 == id }
        board.clear(job: id)
        await journal.remove(id)
        markChanged()
    }

    /// “Clear” in the popover: removes all finished jobs.
    public func clearFinished() async {
        for id in order where jobs[id]?.record.state.isFinished == true { await remove(id) }
    }

    // MARK: - Observation

    /// A stream of snapshots: the current state immediately, then updates (coalesced, about 4 per second while active).
    public func snapshots() -> AsyncStream<TransferSnapshot> {
        let (stream, continuation) = AsyncStream<TransferSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        subscribers[id] = continuation
        continuation.onTermination = { _ in Task { await self.unsubscribe(id) } }
        continuation.yield(makeSnapshot())
        return stream
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    public func snapshot() -> TransferSnapshot { makeSnapshot() }

    public func jobSnapshot(_ id: UUID) -> TransferJobSnapshot? {
        guard jobs[id] != nil else { return nil }
        return jobSnapshotValue(id)
    }

    /// Items of a job (loaded on demand: failed first, then active, then the rest).
    public func items(of id: UUID) -> [TransferItemSnapshot] {
        guard let job = jobs[id] else { return [] }
        func rank(_ state: TransferItemState) -> Int {
            switch state {
            case .failed, .needsAccess, .localFileChanged: 0
            case .running: 1
            case .queued: 2
            default: 3
            }
        }
        return job.record.items.enumerated().sorted { lhs, rhs in
            let (l, r) = (rank(lhs.element.state), rank(rhs.element.state))
            return l == r ? lhs.offset < rhs.offset : l < r
        }.map { _, item in
            var totalParts: Int?
            if let multipart = item.multipart { totalParts = PartSizing.partCount(for: item.totalBytes, partSize: multipart.partSize) }
            return TransferItemSnapshot(item: item, completedParts: item.multipart?.parts.count, totalParts: totalParts)
        }
    }

    /// Waits until the job is no longer queued/preparing/running and returns its snapshot (nil if removed).
    public func waitUntilSettled(_ id: UUID) async -> TransferJobSnapshot? {
        guard let job = jobs[id] else { return nil }
        if !isUnsettled(job.record.state) { return jobSnapshotValue(id) }
        return await withCheckedContinuation { continuation in
            waiters[id, default: []].append(continuation)
        }
    }

    private func isUnsettled(_ state: TransferJobState) -> Bool {
        state == .queued || state == .preparing || state == .running
    }

    private func notifyWaiters(_ id: UUID) {
        guard let state = jobs[id]?.record.state, !isUnsettled(state), let list = waiters.removeValue(forKey: id) else { return }
        let snapshot = jobSnapshotValue(id)
        for waiter in list { waiter.resume(returning: snapshot) }
    }

    func markChanged(_ id: UUID? = nil) {
        if let id { jobs[id]?.runtime.dirty = true }
        changed = true
        guard ticker == nil else { return }
        ticker = Task { await self.tick() }
    }

    private func tick() async {
        while true {
            try? await Task.sleep(nanoseconds: 250_000_000)
            let active = jobs.values.contains { $0.record.state.isActive }
            if changed || active {
                changed = false
                let snapshot = makeSnapshot()
                for continuation in subscribers.values { continuation.yield(snapshot) }
            }
            pruneHistory(force: false)
            if !active && !changed {
                ticker = nil
                return
            }
        }
    }

    private func pruneHistory(force: Bool) {
        guard force || Date().timeIntervalSince(lastPrune) > 60, let retention = configuration.historyRetention else { return }
        lastPrune = Date()
        let expired = order.filter { id in
            guard let record = jobs[id]?.record, record.state.isFinished else { return false }
            return Date().timeIntervalSince(record.finishedAt ?? record.createdAt) > retention
        }
        for id in expired {
            jobs[id] = nil
            board.clear(job: id)
            Task { await journal.remove(id) }
        }
        if !expired.isEmpty {
            order.removeAll { expired.contains($0) }
            changed = true
        }
    }

    private func makeSnapshot() -> TransferSnapshot {
        let list = order.compactMap { id in jobs[id] != nil ? jobSnapshotValue(id) : nil }
        let active = list.filter { $0.state.isActive || $0.state == .queued }
        return TransferSnapshot(
            jobs: list,
            activeJobs: list.filter { $0.state.isActive }.count,
            interruptedJobs: list.filter { $0.state == .interrupted }.count,
            jobsNeedingAttention: list.filter { [.needsAccess, .needsSignIn].contains($0.state) || $0.isAwaitingDecision
                || $0.pauseReason == .encryptionRejected }.count,
            totalBytes: active.reduce(0) { $0 + $1.totalBytes },
            transferredBytes: active.reduce(0) { $0 + $1.transferredBytes },
            speed: active.reduce(0) { $0 + $1.speed },
            failedJobs: list.filter { $0.state == .failed || ($0.state == .completed && $0.failedItems > 0) }.count)
    }

    private func jobSnapshotValue(_ id: UUID) -> TransferJobSnapshot {
        let job = jobs[id]!
        let active = job.record.state.isActive
        if !active, !job.runtime.dirty, let cached = job.runtime.cachedSnapshot { return cached }
        var total: Int64 = 0, done: Int64 = 0
        var completed = 0, skipped = 0, failed = 0, access = 0, changedFiles = 0
        for item in job.record.items {
            total += item.totalBytes
            done += item.state == .skipped ? item.totalBytes : item.transferredBytes
            switch item.state {
            case .completed: completed += 1
            case .skipped: skipped += 1
            case .failed, .cancelled: failed += item.state == .failed ? 1 : 0
            case .needsAccess: access += 1
            case .localFileChanged: changedFiles += 1
            default: break
            }
        }
        if active { done += board.total(job: id) }
        done = min(done, total)
        var runtime = job.runtime
        if active { runtime.speed.add(bytes: done) } else { runtime.speed.reset() }
        let speed = max(0, runtime.speed.bytesPerSecond)
        let snapshot = TransferJobSnapshot(
            id: id, kind: job.record.kind, accountID: job.record.accountID, title: job.record.title, spec: job.record.spec,
            state: job.record.state, pauseReason: job.record.pauseReason, createdAt: job.record.createdAt,
            finishedAt: job.record.finishedAt, totalBytes: total, transferredBytes: done,
            totalItems: job.record.items.count, completedItems: completed, skippedItems: skipped, failedItems: failed,
            itemsNeedingAccess: access, itemsWithChangedLocalFile: changedFiles, speed: speed,
            estimatedTimeRemaining: speed > 1 && total > done ? Double(total - done) / speed : nil,
            error: job.record.error, underlyingError: job.runtime.underlyingError,
            isAwaitingDecision: job.runtime.awaitingDecision > 0, preparedItems: job.runtime.preparedItems,
            note: job.record.note)
        runtime.cachedSnapshot = snapshot
        runtime.dirty = false
        jobs[id]?.runtime = runtime
        return snapshot
    }

    // MARK: - Record mutation & persistence

    func mutate(_ id: UUID, _ body: (inout TransferJobRecord) -> Void) {
        guard jobs[id] != nil else { return }
        body(&jobs[id]!.record)
        jobs[id]!.record.revision += 1
        jobs[id]!.runtime.dirty = true
        markChanged()
    }

    func persist(_ id: UUID, immediately: Bool = false) async {
        guard let record = jobs[id]?.record else { return }
        await journal.save(record, immediately: immediately)
    }

    /// Flushes pending journal writes.
    public func flushJournal() async {
        await journal.flushAll()
    }

    /// Call before the app quits: stops all work without changing job states (unfinished jobs come back
    /// as `interrupted` on the next `restore()`), flushes the journal and closes the sessions.
    public func shutdown() async {
        let runners = jobs.values.compactMap(\.runtime.runner)
        for id in order {
            jobs[id]?.runtime.generation += 1
            jobs[id]?.runtime.runner?.cancel()
        }
        for runner in runners { await runner.value }
        for id in order { await persist(id) }
        await journal.flushAll()
        for job in jobs.values { releaseGrants(job.runtime.grants) }
        for accountID in Array(connections.keys) { invalidateConnection(accountID: accountID) }
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
        for id in Array(waiters.keys) {
            for waiter in waiters.removeValue(forKey: id) ?? [] { waiter.resume(returning: nil) }
        }
    }

    // MARK: - Running

    private func startRunner(_ id: UUID) {
        guard var job = jobs[id] else { return }
        let previous = job.runtime.runner
        previous?.cancel()
        job.runtime.generation += 1
        let generation = job.runtime.generation
        job.record.state = job.record.expanded ? .running : .preparing
        if job.record.startedAt == nil { job.record.startedAt = Date() }
        job.record.revision += 1
        job.runtime.dirty = true
        job.runtime.speed.reset()
        jobs[id] = job
        jobs[id]!.runtime.runner = Task {
            await previous?.value
            await self.runJob(id, generation: generation)
        }
        markChanged()
    }

    private func stopRunner(_ id: UUID) {
        guard jobs[id] != nil else { return }
        jobs[id]!.runtime.generation += 1
        jobs[id]!.runtime.runner?.cancel()
        board.clear(job: id)
    }

    func isCurrent(_ id: UUID, _ generation: Int) -> Bool {
        jobs[id]?.runtime.generation == generation
    }

    private func runJob(_ id: UUID, generation: Int) async {
        guard let record = jobs[id]?.record, isCurrent(id, generation) else { return }
        await persist(id)
        do {
            let context = try await makeContext(jobID: id, kind: record.kind, accountID: record.accountID, spec: record.spec)
            guard isCurrent(id, generation) else { return }
            if !record.expanded {
                let items = try await Self.expand(context, record: record)
                guard isCurrent(id, generation) else { return }
                mutate(id) { record in
                    record.items = items
                    record.expanded = true
                    record.largeOperationConfirmed = true
                    record.state = .running
                }
                jobs[id]?.runtime.itemIndex = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) })
                await persist(id, immediately: true)
            }
            try await execute(context, generation: generation)
            guard isCurrent(id, generation) else { return }
            await finish(id)
        } catch {
            await handleJobError(id, generation: generation, error: error)
        }
    }

    private func execute(_ context: JobContext, generation: Int) async throws {
        let id = context.jobID
        guard let record = jobs[id]?.record else { return }
        let pending = record.items.filter { $0.state == .queued }
        switch record.spec {
        case .delete:
            try await Self.runDeletes(context, itemIDs: pending.map(\.id))
        case .copy(let spec):
            let toCopy = pending.filter { !$0.sourceDeletePending }
            await runItems(context, itemIDs: toCopy.map(\.id))
            if spec.isMove, isCurrent(id, generation) {
                let toDelete = jobs[id]?.record.items.filter { $0.sourceDeletePending } ?? []
                try await Self.deleteMovedSources(context, items: toDelete)
            }
        default:
            await runItems(context, itemIDs: pending.map(\.id))
        }
        try Task.checkCancellation()
    }

    private func runItems(_ context: JobContext, itemIDs: [UUID]) async {
        let slots = fileSlots
        await withTaskGroup(of: Void.self) { group in
            for itemID in itemIDs {
                do { try await slots.acquire() } catch { break }
                group.addTask {
                    await Self.processItem(context, itemID: itemID)
                    await slots.release()
                }
            }
        }
    }

    private func finish(_ id: UUID) async {
        guard let record = jobs[id]?.record, record.state == .running || record.state == .preparing else { return }
        mutate(id) { record in
            // Nothing should be left at this point (re-queues always come with a job state change).
            for index in record.items.indices where record.items[index].state == .queued || record.items[index].state == .running {
                record.items[index].state = .failed
                record.items[index].error = TransferErrorInfo(message: "The item wasn’t transferred")
            }
        }
        let items = jobs[id]?.record.items ?? []
        mutate(id) { record in
            if items.contains(where: { $0.state == .needsAccess }) {
                record.state = .needsAccess
            } else if !items.isEmpty && items.allSatisfy({ $0.state == .failed }) {
                record.state = .failed
                record.error = items.first?.error
                record.finishedAt = Date()
            } else {
                record.state = .completed
                record.finishedAt = Date()
            }
        }
        jobs[id]?.runtime.runner = nil
        releaseGrants(jobs[id]?.runtime.grants ?? [:])
        jobs[id]?.runtime.grants = [:]
        board.clear(job: id)
        await persist(id, immediately: true)
        notifyWaiters(id)
    }

    private func handleJobError(_ id: UUID, generation: Int, error: any Error) async {
        guard isCurrent(id, generation), let record = jobs[id]?.record else { return }
        switch ErrorClassifier.classify(error, provider: provider) {
        case .cancelled:
            if Task.isCancelled { return }
            if case TransferError.stopped = error {
                await cancel(id)
                return
            }
            fallthrough
        case .permanent, .transient, .localFileChanged:
            mutate(id) {
                $0.state = .failed
                $0.error = TransferErrorInfo(error)
                $0.finishedAt = Date()
            }
            jobs[id]?.runtime.underlyingError = error
        case .signIn:
            await signInRequired(accountID: record.accountID, error: error)
            return
        case .needsAccess:
            mutate(id) { $0.state = .needsAccess; $0.error = TransferErrorInfo(error) }
            jobs[id]?.runtime.underlyingError = error
        }
        stopRunner(id)
        await persist(id, immediately: true)
        notifyWaiters(id)
    }

    /// Pauses every unfinished job of the account until the user signs in again.
    func signInRequired(accountID: String, error: any Error) async {
        invalidateConnection(accountID: accountID)
        for id in order {
            guard let record = jobs[id]?.record, record.accountID == accountID,
                  [.queued, .preparing, .running].contains(record.state) else { continue }
            stopRunner(id)
            mutate(id) { record in
                record.state = .needsSignIn
                record.error = TransferErrorInfo(error)
                for index in record.items.indices where record.items[index].state == .running {
                    record.items[index].state = .queued
                }
            }
            jobs[id]?.runtime.underlyingError = error
            await persist(id, immediately: true)
            notifyWaiters(id)
        }
    }

    /// The destination (download) can't be accessed: the whole job waits for Grant Access / Choose Another Folder.
    func jobNeedsAccess(_ id: UUID, error: any Error) async {
        guard let state = jobs[id]?.record.state, state.isActive || state == .queued else { return }
        stopRunner(id)
        mutate(id) { record in
            record.state = .needsAccess
            record.error = TransferErrorInfo(error)
            for index in record.items.indices where record.items[index].state == .running || record.items[index].state == .needsAccess {
                record.items[index].state = .queued
            }
        }
        jobs[id]?.runtime.underlyingError = error
        await persist(id, immediately: true)
        notifyWaiters(id)
    }

    /// The server rejected the job's encryption settings: pause the whole job instead of failing every item.
    func pauseForRejectedOptions(_ id: UUID, error: any Error) async {
        guard let state = jobs[id]?.record.state, state.isActive else { return }
        stopRunner(id)
        mutate(id) { record in
            record.state = .paused
            record.pauseReason = .encryptionRejected
            record.error = TransferErrorInfo(error)
            for index in record.items.indices where record.items[index].state == .running || record.items[index].state == .failed {
                let rejected = record.items[index].error?.serviceError.map { ErrorClassifier.isOptionsRejection($0) } ?? false
                if record.items[index].state == .failed && !rejected { continue }
                record.items[index].state = .queued
                record.items[index].error = nil
            }
        }
        jobs[id]?.runtime.underlyingError = error
        await persist(id, immediately: true)
        notifyWaiters(id)
    }

    private func cleanUpCancelled(_ id: UUID) async {
        guard let record = jobs[id]?.record, record.state == .cancelled else { return }
        releaseGrants(jobs[id]?.runtime.grants ?? [:])
        jobs[id]?.runtime.grants = [:]
        board.clear(job: id)
        var aborts: [(String, String, String)] = []
        var partials: [URL] = []
        switch record.spec {
        case .upload(let spec):
            for item in record.items where item.state == .cancelled {
                if let multipart = item.multipart, let key = item.destinationKey { aborts.append((spec.bucket, key, multipart.uploadID)) }
            }
        case .copy(let spec):
            for item in record.items where item.state == .cancelled {
                if let multipart = item.multipart, let key = item.destinationKey { aborts.append((spec.destinationBucket, key, multipart.uploadID)) }
            }
        case .download(let spec):
            if let grant = try? await callbacks.resolveLocation(spec.destination, .writeDestination) {
                for item in record.items where item.state == .cancelled {
                    if let partial = item.partialRelativePath {
                        partials.append(RemotePaths.safeLocalComponents(partial).reduce(grant.url) { $0.appendingPathComponent($1) })
                    }
                }
                for url in partials { try? FileManager.default.removeItem(at: url) }
                grant.release()
            }
        case .delete:
            break
        }
        if !aborts.isEmpty, let (connection, _) = try? await connection(for: record.accountID) {
            for (bucket, key, uploadID) in aborts {
                try? await connection.client.abortMultipartUpload(bucket: bucket, key: key, uploadID: uploadID)
            }
        }
        mutate(id) { record in
            for index in record.items.indices where record.items[index].multipart != nil && record.items[index].state == .cancelled {
                record.items[index].multipart = nil
            }
        }
        await persist(id, immediately: true)
    }

    // MARK: - Connections & local access

    func makeContext(jobID: UUID, kind: TransferJobKind, accountID: String, spec: TransferJobSpec) async throws -> JobContext {
        let (connection, session) = try await connection(for: accountID)
        return JobContext(
            engine: self, jobID: jobID, kind: kind, accountID: accountID, spec: spec,
            client: connection.client, session: session, config: configuration,
            retry: RetryPolicy(maxRetries: configuration.maxRetries, baseDelay: configuration.retryBaseDelay, provider: provider),
            callbacks: callbacks, uploadLimiter: uploadLimiter, downloadLimiter: downloadLimiter, board: board)
    }

    func connection(for accountID: String) async throws -> (TransferConnection, TransferSession) {
        if let task = connections[accountID] {
            do { return try await task.value } catch {
                connections[accountID] = nil
                throw error
            }
        }
        let provider = self.provider
        let task = Task<(TransferConnection, TransferSession), any Error> {
            let connection = try await provider.connection(for: accountID)
            let session = TransferSession(configuration: connection.sessionConfiguration, trustDelegate: connection.sessionDelegate)
            return (connection, session)
        }
        connections[accountID] = task
        do { return try await task.value } catch {
            connections[accountID] = nil
            throw error
        }
    }

    /// Resolves (and caches for the run) a local location. Failure → `TransferError.noAccess`.
    func grant(_ id: UUID, location: LocalLocation, purpose: LocalAccessPurpose) async throws -> URL {
        let cacheKey = "\(purpose.rawValue):\(location.path)"
        if let grant = jobs[id]?.runtime.grants[cacheKey] { return grant.url }
        if jobs[id]?.runtime.grantFailures[cacheKey] != nil { throw TransferError.noAccess(location.path) }
        do {
            let grant = try await callbacks.resolveLocation(location, purpose)
            if jobs[id]?.runtime.grants[cacheKey] != nil || jobs[id] == nil {
                grant.release()
                return jobs[id]?.runtime.grants[cacheKey]?.url ?? grant.url
            }
            jobs[id]?.runtime.grants[cacheKey] = grant
            return grant.url
        } catch {
            jobs[id]?.runtime.grantFailures[cacheKey] = error
            throw TransferError.noAccess(location.path)
        }
    }

    private func releaseGrants(_ grants: [String: LocalAccessGrant]) {
        for grant in grants.values { grant.release() }
    }

    // MARK: - Worker callbacks

    func itemSnapshot(_ id: UUID, itemID: UUID) -> TransferItem? {
        guard let index = jobs[id]?.runtime.itemIndex[itemID] else { return nil }
        return jobs[id]?.record.items[index]
    }

    /// Marks an item running and returns it, or nil when the job is no longer running.
    func beginItem(_ id: UUID, itemID: UUID) -> TransferItem? {
        guard let state = jobs[id]?.record.state, state == .running,
              let index = jobs[id]?.runtime.itemIndex[itemID],
              jobs[id]?.record.items[index].state == .queued else { return nil }
        mutate(id) { $0.items[index].state = .running; $0.items[index].error = nil }
        return jobs[id]?.record.items[index]
    }

    func updateItem(_ id: UUID, itemID: UUID, persistNow: Bool = false, _ body: @Sendable (inout TransferItem) -> Void) async {
        guard let index = jobs[id]?.runtime.itemIndex[itemID] else { return }
        mutate(id) { body(&$0.items[index]) }
        await persist(id, immediately: persistNow)
    }

    func finishItem(_ id: UUID, itemID: UUID, state: TransferItemState, error: (any Error)? = nil) async {
        guard let index = jobs[id]?.runtime.itemIndex[itemID] else { return }
        // A cancelled job keeps its items cancelled.
        if jobs[id]?.record.state == .cancelled && state != .completed { return }
        mutate(id) { record in
            record.items[index].state = state
            record.items[index].error = error.map(TransferErrorInfo.init)
            if state == .completed { record.items[index].transferredBytes = record.items[index].totalBytes }
        }
        await persist(id)
    }

    func setPrepared(_ id: UUID, count: Int) {
        jobs[id]?.runtime.preparedItems = count
        markChanged(id)
    }

    func setNote(_ id: UUID, _ note: String?) {
        mutate(id) { $0.note = note }
    }

    /// Answers a conflict according to the job's policy, the “apply to all” answer or by asking the host.
    func decideConflict(_ id: UUID, name: String, container: String, isRemote: Bool) async -> ConflictResolution {
        guard let job = jobs[id] else { return .stop }
        if let answer = job.record.conflictApplyToAll { return answer }
        switch job.record.conflictPolicy ?? configuration.conflictPolicy {
        case .replace: return .replace
        case .skip: return .skip
        case .keepBoth: return .keepBoth
        case .ask: break
        }
        let gate = job.runtime.conflictGate
        jobs[id]?.runtime.awaitingDecision += 1
        markChanged(id)
        defer {
            jobs[id]?.runtime.awaitingDecision -= 1
            markChanged(id)
        }
        do { try await gate.acquire() } catch { return .stop }
        if let answer = jobs[id]?.record.conflictApplyToAll {
            await gate.release()
            return answer
        }
        let conflict = TransferConflict(jobID: id, jobKind: job.record.kind, name: name, container: container, isRemote: isRemote,
                                        pendingConflicts: max(0, (jobs[id]?.runtime.awaitingDecision ?? 1) - 1))
        let decision = await callbacks.resolveConflict(conflict)
        if decision.applyToAll { mutate(id) { $0.conflictApplyToAll = decision.resolution } }
        await gate.release()
        return decision.resolution
    }
}

struct TransferCacheError: Error, CustomStringConvertible {
    var info: TransferErrorInfo
    var description: String { info.message }
}

enum SHA256Hex {
    static func short(_ value: String) -> String {
        String(SigV4.sha256Hex(Data(value.utf8)).prefix(24))
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
