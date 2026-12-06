import AppKit
import BucketeerAccounts
import BucketeerCore
import BucketeerTransfer
import Foundation

// MARK: - Connections

/// Engine connections backed by the app's account sessions: the same client, credentials, pinned
/// certificate (`PinnedTrustDelegate`) and session configuration (proxy for the SSH tunnel) as browsing.
struct AppTransferClientProvider: TransferClientProvider {
    func connection(for accountID: String) async throws -> TransferConnection {
        let session: AccountSession? = await MainActor.run {
            UUID(uuidString: accountID).flatMap { AppModel.shared.session($0) }
        }
        guard let session else {
            // A Cocoa error is “permanent” for the engine: the job fails instead of waiting for sign-in.
            throw NSError(domain: NSCocoaErrorDomain, code: CocoaError.Code.featureUnsupported.rawValue,
                          userInfo: [NSLocalizedDescriptionKey: String(localized: "The account of this transfer was removed.")])
        }
        // Starts the SSH tunnel when the account uses one; the configuration carries its SOCKS proxy.
        let prepared = try await session.preparedConnection()
        return TransferConnection(client: prepared.connection.client, sessionConfiguration: prepared.sessionConfiguration,
                                  sessionDelegate: prepared.sessionDelegate)
    }
}

// MARK: - Local locations (sandbox)

/// Security-scoped bookmarks for upload sources and download destinations, so resumable transfers
/// survive a relaunch without asking again (spec 6.6, 9.8).
enum LocalBookmarks {
    static var isSandboxed: Bool { ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil }

    /// A location for a URL the user picked or dropped (or that lies in the container / ~/Downloads).
    static func location(for url: URL, bookmark: Data? = nil) -> LocalLocation {
        let data = bookmark ?? (try? url.bookmarkData(options: isSandboxed ? [.withSecurityScope] : [],
                                                      includingResourceValuesForKeys: nil, relativeTo: nil))
        return LocalLocation(url: url, bookmark: data)
    }

    /// Resolves a persisted location; throwing makes the engine report “Needs access”.
    static func resolve(_ location: LocalLocation, purpose: LocalAccessPurpose) throws -> LocalAccessGrant {
        guard let bookmark = location.bookmark else {
            // ~/Downloads (entitlement) and the container need no grant.
            if purpose == .readSource, !FileManager.default.fileExists(atPath: location.path) {
                throw CocoaError(.fileReadNoSuchFile)
            }
            return LocalAccessGrant(url: location.url)
        }
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: isSandboxed ? [.withSecurityScope] : [],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        let accessing = url.startAccessingSecurityScopedResource()
        guard FileManager.default.fileExists(atPath: url.path) else {
            if accessing { url.stopAccessingSecurityScopedResource() }
            throw CocoaError(.fileNoSuchFile)
        }
        return LocalAccessGrant(url: url) { if accessing { url.stopAccessingSecurityScopedResource() } }
    }
}

// MARK: - Settings → engine configuration

/// Settings ▸ Transfers and Settings ▸ General (large operations) mapped to the engine configuration.
enum TransferSettingsMapping {
    static func configuration(_ defaults: UserDefaults = .standard, cacheDirectory: URL? = nil) -> TransferConfiguration {
        var config = TransferConfiguration()
        func int(_ key: String) -> Int { defaults.integer(forKey: key) }
        config.maxConcurrentFiles = min(16, max(1, int(SettingsKey.simultaneousTransfers)))
        config.maxConcurrentParts = min(16, max(1, int(SettingsKey.partsPerFile)))
        let mib: Int64 = 1024 * 1024
        config.multipartThreshold = Int64(max(5, int(SettingsKey.multipartThresholdMB))) * mib
        let part = int(SettingsKey.partSizeMB)
        config.partSize = part > 0 ? Int64(max(5, part)) * mib : nil
        config.maxRetries = max(0, int(SettingsKey.retryCount))
        config.uploadSpeedLimit = defaults.bool(forKey: SettingsKey.limitUpload)
            ? Int64(max(1, int(SettingsKey.uploadLimitMBps))) * 1_000_000 : nil
        config.downloadSpeedLimit = defaults.bool(forKey: SettingsKey.limitDownload)
            ? Int64(max(1, int(SettingsKey.downloadLimitMBps))) * 1_000_000 : nil
        config.verifyChecksums = defaults.bool(forKey: SettingsKey.verifyChecksums)
        config.conflictPolicy = ConflictPolicy(rawValue: defaults.string(forKey: SettingsKey.conflictPolicy) ?? "ask") ?? .ask
        // The threshold can be raised but not turned off (spec 5.7).
        config.largeOperationThreshold = LargeOperationThreshold(objects: max(1, int(SettingsKey.largeOperationObjects)),
                                                                 bytes: Int64(max(1, int(SettingsKey.largeOperationGB))) * 1_000_000_000)
        switch defaults.string(forKey: SettingsKey.removeFinished) {
        case "manual": config.historyRetention = nil
        case "week": config.historyRetention = 7 * 24 * 60 * 60
        default: config.historyRetention = 24 * 60 * 60
        }
        config.guessContentType = defaults.bool(forKey: SettingsKey.guessContentType)
        config.cacheDirectory = cacheDirectory
        return config
    }
}

// MARK: - Service

/// The transfer engine wired into the app: job creation, prompts (conflicts, large operations),
/// settings, restore at launch, listing refresh, notifications and the Dock tile.
@MainActor @Observable
final class EngineTransferService: TransferService {
    @ObservationIgnored let engine: TransferEngine
    let monitor: TransferMonitor
    /// Bumped when the popover should open by itself (first transfer ever, spec 6.4).
    private(set) var popoverRequest = 0
    /// “Resume All” was used: the banner now reports what still needs attention (spec 6.8).
    var resumeAllUsed = false
    /// Jobs whose large-operation sheet was already shown by the app (never two sheets in a row).
    @ObservationIgnored private var preconfirmed: Set<UUID> = []
    @ObservationIgnored private var pendingSubmissions = 0
    @ObservationIgnored private var lastStates: [UUID: TransferJobState] = [:]
    @ObservationIgnored private var observer: Task<Void, Never>?
    @ObservationIgnored private var started = false
    @ObservationIgnored private let startedAt = Date()
    @ObservationIgnored private var connectionFingerprints: [UUID: String] = [:]
    @ObservationIgnored private var configuration: TransferConfiguration
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored let cacheDirectory: URL
    @ObservationIgnored private let stagingDirectory: URL
    /// Post-processing for “Download This Version” (rename once finished).
    @ObservationIgnored private var renames: [UUID: (folder: URL, name: String, destination: LocalLocation)] = [:]

    static let firstTransferKey = "transfersPopoverShown"

    init() {
        let fm = FileManager.default
        let support = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fm.temporaryDirectory
        let caches = (try? fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fm.temporaryDirectory
        let journal = support.appending(path: "Bucketeer/transfers", directoryHint: .isDirectory)
        try? fm.createDirectory(at: journal, withIntermediateDirectories: true)
        // Cleared on quit and by Settings ▸ Advanced ▸ Clear Now (spec 3.5).
        cacheDirectory = caches.appending(path: "Opened", directoryHint: .isDirectory)
        stagingDirectory = caches.appending(path: "Bucketeer/Staging", directoryHint: .isDirectory)
        configuration = TransferSettingsMapping.configuration(cacheDirectory: cacheDirectory)
        let callbacks = TransferCallbacks(
            resolveLocation: { location, purpose in try LocalBookmarks.resolve(location, purpose: purpose) },
            resolveConflict: { conflict in await TransferPromptCenter.resolveConflict(conflict) },
            confirmLargeOperation: { prompt in await TransferPromptCenter.confirmLargeOperation(prompt) })
        engine = TransferEngine(configuration: configuration, journalDirectory: journal,
                                provider: AppTransferClientProvider(), callbacks: callbacks)
        monitor = TransferMonitor(engine: engine)
    }

    // MARK: Lifecycle

    /// Restores the journal (unfinished jobs come back as “Interrupted”) and starts observing. Called at launch.
    func start() {
        guard !started else { return }
        started = true
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                                                  queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.settingsChanged() }
        }
        let engine = self.engine
        Task {
            await engine.restore()
            let snapshot = await engine.snapshot()
            for job in snapshot.jobs { self.lastStates[job.id] = job.state }
            if UserDefaults.standard.bool(forKey: SettingsKey.resumeOnLaunch), snapshot.interruptedJobs > 0 {
                await engine.resumeAll()
            }
            self.observe()
        }
        watchConnections()
    }

    /// Engine sessions are cached per account: drop them when the account's endpoint, credentials, certificate or
    /// SSH tunnel (and so its SOCKS port) changes.
    private func watchConnections() {
        let fingerprints = withObservationTracking {
            Dictionary(uniqueKeysWithValues: AppModel.shared.sessions.map { id, session in
                (id, "\(session.account)|\(session.tunnel.map { "\(ObjectIdentifier($0))" } ?? "-")|\(session.tunnel?.socksPort ?? 0)")
            })
        } onChange: {
            Task { @MainActor [weak self] in self?.watchConnections() }
        }
        for (id, fingerprint) in fingerprints where connectionFingerprints[id] != nil && connectionFingerprints[id] != fingerprint {
            let engine = self.engine
            Task { await engine.invalidateConnection(accountID: id.uuidString) }
        }
        connectionFingerprints = fingerprints
    }

    /// Stops all work without changing job states (they come back as “Interrupted”), flushes the journal.
    func shutdown() async {
        observer?.cancel()
        await engine.shutdown()
        endActivity()
    }

    private func settingsChanged() {
        let new = TransferSettingsMapping.configuration(cacheDirectory: cacheDirectory)
        guard new != configuration else { return }
        configuration = new
        Task { await engine.updateConfiguration(new) }
    }

    private func observe() {
        observer = Task { [weak self] in
            guard let stream = await self?.engine.snapshots() else { return }
            for await snapshot in stream {
                guard let self else { return }
                self.process(snapshot)
            }
        }
    }

    // MARK: Snapshot processing (listings, notifications, Dock, sleep)

    private func process(_ snapshot: TransferSnapshot) {
        var seen = Set<UUID>()
        for job in snapshot.jobs {
            seen.insert(job.id)
            // A job created and finished between two snapshots still counts as having run.
            let previous = lastStates[job.id] ?? (job.createdAt >= startedAt ? .queued : nil)
            lastStates[job.id] = job.state
            guard let previous, previous != job.state else { continue }
            if job.state == .completed || job.state == .failed || job.state == .cancelled {
                jobFinished(job, wasActive: previous.isActive || previous == .queued)
            }
        }
        for id in lastStates.keys where !seen.contains(id) { lastStates[id] = nil }
        TransferDockTile.update(snapshot: snapshot)
        if snapshot.activeJobs > 0 { beginActivity() } else { endActivity() }
    }

    private func jobFinished(_ job: TransferJobSnapshot, wasActive: Bool) {
        if job.kind != .open {
            refreshListings(after: job)
            if let rename = renames.removeValue(forKey: job.id), job.state == .completed {
                finishVersionDownload(rename)
            }
        }
        guard wasActive, job.kind != .open, job.state != .cancelled else { return }
        TransferNotifications.jobFinished(job)
    }

    private func refreshListings(after job: TransferJobSnapshot) {
        guard let accountID = UUID(uuidString: job.accountID) else { return }
        var buckets: [String] = []
        switch job.spec {
        case .upload(let spec): buckets = [spec.bucket]
        case .copy(let spec): buckets = spec.isMove ? [spec.destinationBucket, spec.sourceBucket] : [spec.destinationBucket]
        case .delete(let spec): buckets = [spec.bucket]
        case .download: return
        }
        guard job.completedItems > 0 || job.kind == .delete || job.kind == .move else { return }
        for bucket in Set(buckets) {
            AppModel.shared.listings.invalidate(accountID: accountID, bucket: bucket)
            for browser in TransferWindows.browsers where browser.location?.accountID == accountID && browser.location?.bucket == bucket {
                browser.currentListing?.ensureLoaded()
                if browser.viewMode == .columns {
                    for prefix in browser.columnPrefixes { browser.listing(prefix: prefix)?.ensureLoaded() }
                }
            }
        }
    }

    private func beginActivity() {
        guard activity == nil else { return }
        // Keep the Mac awake only while something is transferring (spec 6.6).
        activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                         reason: "Transferring files")
    }

    private func endActivity() {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    // MARK: Summary

    var summary: TransferSummary {
        let snapshot = monitor.snapshot
        let busy = snapshot.jobs.filter { ($0.state.isActive || $0.state == .queued) && $0.kind != .open }
        return TransferSummary(activeCount: busy.count,
                               fractionCompleted: busy.isEmpty ? nil : snapshot.fractionCompleted,
                               failedCount: snapshot.failedJobs,
                               interruptedCount: snapshot.interruptedJobs,
                               speed: snapshot.speed)
    }

    /// Jobs listed in the UI (cache downloads for “Open” are shown too, like Safari's downloads).
    var jobs: [TransferJobSnapshot] { monitor.snapshot.jobs }

    /// Jobs that need a decision (spec 6.8 “N transfers need your attention”).
    var attentionCount: Int {
        monitor.snapshot.jobs.filter(Self.needsAttention).count
    }

    nonisolated static func needsAttention(_ job: TransferJobSnapshot) -> Bool {
        if [.needsAccess, .needsSignIn].contains(job.state) || job.isAwaitingDecision || job.pauseReason == .encryptionRejected {
            return true
        }
        return job.itemsWithChangedLocalFile > 0 && job.state != .cancelled
    }

    // MARK: Creating jobs

    private func submit(_ body: () async -> UUID) async -> UUID {
        pendingSubmissions += 1
        let id = await body()
        pendingSubmissions -= 1
        noteJobAdded()
        return id
    }

    #if DEBUG
    func requestPopoverForTesting() { popoverRequest += 1 }
    #endif

    private func noteJobAdded() {
        if !UserDefaults.standard.bool(forKey: Self.firstTransferKey) {
            UserDefaults.standard.set(true, forKey: Self.firstTransferKey)
            popoverRequest += 1
        }
    }

    @discardableResult
    func upload(files: [URL], to destination: Location, options: UploadOptions?) async -> UUID? {
        guard !files.isEmpty else { return nil }
        let sources = files.map { LocalBookmarks.location(for: $0) }
        let engineOptions = (options ?? UploadOptions()).engineOptions
        if let key = options?.kmsKeyID, options?.encryption == .sseKMS { UploadDefaults.noteKMSKey(key, accountID: destination.accountID) }
        let engine = self.engine
        return await submit {
            await engine.upload(sources, toBucket: destination.bucket, prefix: destination.prefix,
                                accountID: destination.accountID.uuidString, options: engineOptions)
        }
    }

    /// Resolves “Save downloads to” or a picked folder into an engine location.
    func downloadLocation(_ destination: DownloadDestination) throws -> LocalLocation {
        switch destination {
        case .folder(let url):
            return LocalBookmarks.location(for: url)
        case .settingsDefault:
            let setting = UserDefaults.standard.string(forKey: SettingsKey.saveDownloadsTo) ?? "downloads"
            if let id = UUID(uuidString: setting),
               let grant = AppModel.shared.folderGrants.first(where: { $0.id == id }) {
                let url = try AppModel.shared.folderAccess.url(forGrant: id)
                return LocalLocation(url: url, bookmark: grant.bookmark)
            }
            return LocalLocation(url: try Self.downloadsFolder())
        }
    }

    nonisolated static func downloadsFolder() throws -> URL {
        try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    }

    @discardableResult
    func download(accountID: UUID, bucket: String, keys: [String], prefixes: [String],
                  to destination: DownloadDestination) async throws -> UUID? {
        let entries = prefixes.map(RemoteEntry.prefix) + keys.map { RemoteEntry.object($0) }
        guard !entries.isEmpty else { return nil }
        let location = try downloadLocation(destination)
        let engine = self.engine
        return await submit {
            await engine.download(entries, fromBucket: bucket, accountID: accountID.uuidString, to: location)
        }
    }

    /// Downloads into a private staging folder, then moves the file to the destination under its new name.
    func downloadVersion(_ request: DownloadRequest, to destination: DownloadDestination) async throws {
        let location = try downloadLocation(destination)
        let folder = stagingDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = request.fileNameOverride ?? PathParser.lastSegment(request.key)
        let engine = self.engine
        let id = await submit {
            await engine.download([.object(request.key, versionID: request.versionID)], fromBucket: request.bucket,
                                  accountID: request.accountID.uuidString, to: LocalLocation(url: folder))
        }
        renames[id] = (folder, name, location)
    }

    private func finishVersionDownload(_ rename: (folder: URL, name: String, destination: LocalLocation)) {
        let fm = FileManager.default
        guard let file = try? fm.contentsOfDirectory(at: rename.folder, includingPropertiesForKeys: nil)
            .first(where: { !$0.lastPathComponent.hasSuffix(".part") }) else { return }
        do {
            let grant = try LocalBookmarks.resolve(rename.destination, purpose: .writeDestination)
            defer { grant.release() }
            var target = grant.url.appending(path: rename.name)
            let base = (rename.name as NSString).deletingPathExtension, ext = (rename.name as NSString).pathExtension
            var counter = 2
            while fm.fileExists(atPath: target.path) {
                target = grant.url.appending(path: ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)")
                counter += 1
            }
            try fm.moveItem(at: file, to: target)
            try? fm.removeItem(at: rename.folder)
        } catch {
            TransferWindows.frontBrowser?.show(error)
        }
    }

    func downloadAndOpen(_ item: DownloadRequest) async throws {
        let url = try await engine.downloadToCache(bucket: item.bucket, key: item.key, versionID: item.versionID,
                                                   accountID: item.accountID.uuidString)
        // Read-only, so editors offer “Save As” — nothing is written back (spec 3.5).
        try? FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        NSWorkspace.shared.open(url)
    }

    @discardableResult
    func run(_ job: BackgroundJob, preconfirmed isConfirmed: Bool) async throws -> UUID {
        let engine = self.engine
        let id: UUID
        switch job {
        case .delete(let accountID, let bucket, let keys, let prefixes):
            let entries = prefixes.map(RemoteEntry.prefix) + keys.map { RemoteEntry.object($0) }
            id = await submitConfirmed(isConfirmed) {
                await engine.delete(entries, fromBucket: bucket, accountID: accountID.uuidString)
            }
        case .copy(let accountID, let sourceBucket, let keys, let prefixes, let destination, let move):
            guard destination.accountID == accountID else {
                throw AppError(title: String(localized: "Can’t Copy Between Accounts Yet"),
                               message: String(localized: "Copying via this Mac between accounts or providers isn’t part of this build. Download the items and upload them to the other account."))
            }
            let entries = (prefixes.map(RemoteEntry.prefix) + keys.map { RemoteEntry.object($0) })
                .map { CopyEntry.into(prefix: destination.prefix, source: $0) }
            id = await submitConfirmed(isConfirmed) {
                await engine.copy(entries, fromBucket: sourceBucket, toBucket: destination.bucket,
                                  accountID: accountID.uuidString, move: move)
            }
        case .rename(let accountID, let bucket, let from, let to):
            id = await submitConfirmed(isConfirmed) {
                await engine.rename(bucket: bucket, from: from, to: to, accountID: accountID.uuidString)
            }
        }
        return id
    }

    /// Explicit source → destination copies (undo of a move puts every object back where it was).
    @discardableResult
    func copyEntries(_ entries: [CopyEntry], accountID: UUID, fromBucket: String, toBucket: String, move: Bool) async throws -> UUID {
        let engine = self.engine
        return await submitConfirmed(true) {
            await engine.copy(entries, fromBucket: fromBucket, toBucket: toBucket, accountID: accountID.uuidString, move: move)
        }
    }

    private func submitConfirmed(_ confirmed: Bool, _ body: () async -> UUID) async -> UUID {
        await submit {
            let id = await body()
            if confirmed { preconfirmed.insert(id) }
            return id
        }
    }

    /// Called by the engine's large-operation callback before showing the sheet.
    func isPreconfirmed(_ id: UUID) async -> Bool {
        while pendingSubmissions > 0 { try? await Task.sleep(for: .milliseconds(20)) }
        return preconfirmed.remove(id) != nil
    }

    func waitUntilSettled(_ id: UUID) async -> TransferJobSnapshot? {
        await engine.waitUntilSettled(id)
    }

    // MARK: Controls

    func pauseAll() { Task { await engine.pauseAll() } }

    func resumeAll() {
        resumeAllUsed = true
        Task { await engine.resumeAll() }
    }

    var hasPausableJobs: Bool {
        jobs.contains { [.queued, .preparing, .running].contains($0.state) }
    }

    var hasResumableJobs: Bool {
        jobs.contains { [.paused, .interrupted].contains($0.state) }
    }

    func pause(_ id: UUID) { Task { await engine.pause(id) } }
    func resume(_ id: UUID) { Task { await engine.resume(id) } }
    func cancel(_ id: UUID) { Task { await engine.cancel(id) } }
    func remove(_ id: UUID) { Task { await engine.remove(id) } }
    func retryFailed(_ id: UUID) { Task { await engine.retryFailed(id) } }
    func startOver(_ id: UUID) { Task { await engine.startOver(id) } }
    func clearFinished() { Task { await engine.clearFinished() } }

    func retryAllFailed() {
        let failed = jobs.filter { $0.state == .failed || ($0.state == .completed && $0.failedItems > 0) }.map(\.id)
        Task { for id in failed { await engine.retryFailed(id) } }
    }

    func retrySignIn(accountID: String) {
        if let id = UUID(uuidString: accountID) { AppModel.shared.session(id)?.invalidateConnection() }
        Task { await engine.retrySignIn(accountID: accountID) }
    }

    func items(of id: UUID) async -> [TransferItemSnapshot] {
        await engine.items(of: id)
    }

    /// Grant Access… / Choose Another Folder… for a download destination, Locate… for an upload source.
    func relocate(_ job: TransferJobSnapshot, sourceIndex: Int? = nil, chooseAnother: Bool, window: NSWindow?) async {
        let panel = NSOpenPanel()
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        var expected: URL?
        switch job.spec {
        case .download(let spec):
            expected = spec.destination.url
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.prompt = chooseAnother ? String(localized: "Choose") : String(localized: "Grant Access")
            panel.message = chooseAnother
                ? String(localized: "Choose a folder for the rest of this download.")
                : String(localized: "Select “\(spec.destination.url.lastPathComponent)” to let Bucketeer continue the download.")
        case .upload(let spec):
            guard let index = sourceIndex ?? spec.sources.indices.first else { return }
            expected = spec.sources[index].url
            panel.canChooseFiles = true
            panel.canChooseDirectories = true
            panel.prompt = String(localized: "Grant Access")
            panel.message = String(localized: "Locate “\(spec.sources[index].url.lastPathComponent)” to continue the upload.")
        default:
            return
        }
        if !chooseAnother, let expected {
            panel.directoryURL = expected.deletingLastPathComponent()
            panel.nameFieldStringValue = expected.lastPathComponent
        }
        let response: NSApplication.ModalResponse
        if let window { response = await panel.beginSheetModal(for: window) } else { response = panel.runModal() }
        guard response == .OK, let url = panel.url else { return }
        if case .download = job.spec { try? AppModel.shared.grantFolder(url, purpose: .downloads) }
        let location = LocalBookmarks.location(for: url)
        var index = sourceIndex
        if case .upload(let spec) = job.spec, index == nil { index = spec.sources.indices.first }
        await engine.relocate(job.id, to: location, sourceIndex: index)
        if job.state.isFinished || job.state == .needsAccess { await engine.retryFailed(job.id) }
        await engine.resume(job.id)
    }

    /// “Change Options…” for an upload paused because the server rejected its encryption settings.
    func changeOptions(_ job: TransferJobSnapshot, to options: UploadOptions) {
        Task {
            await engine.updateUploadOptions(job.id, options: options.engineOptions)
            await engine.resume(job.id)
        }
    }

    /// After the user declined a large operation, remove the stopped job from the list.
    func discardDeclined(_ id: UUID) {
        Task {
            _ = await engine.waitUntilSettled(id)
            await engine.remove(id)
        }
    }
}

// MARK: - Windows

/// Live browser windows, for refreshing listings and “Show in Bucket”.
@MainActor
enum TransferWindows {
    private static var entries: [WeakBrowser] = []

    private struct WeakBrowser { weak var browser: BrowserState? }

    static func register(_ browser: BrowserState) {
        entries.removeAll { $0.browser == nil || $0.browser === browser }
        entries.append(WeakBrowser(browser: browser))
    }

    static var browsers: [BrowserState] { entries.compactMap(\.browser) }

    /// The browser of the key window, else the most recently registered one.
    static var frontBrowser: BrowserState? {
        let all = browsers
        return all.first { $0.window?.isKeyWindow == true } ?? all.first { $0.window?.isMainWindow == true }
            ?? all.last { $0.window?.isVisible == true }
    }
}
