import BucketeerCore
import Foundation
import SwiftUI

/// Identifies one cached listing.
struct ListingKey: Hashable, Sendable {
    var accountID: UUID
    var bucket: String
    /// The folder shown (ends with `/` or is empty).
    var folderPrefix: String
    /// Server-side “starts with” filter appended to the prefix (empty = none).
    var startsWith: String = ""
    var versions: Bool = false

    var listPrefix: String { folderPrefix + startsWith }
}

/// Session-lifetime cache of listings per (account, bucket, prefix). ⌘R invalidates.
@MainActor
final class ListingCache {
    private var entries: [ListingKey: FolderListing] = [:]

    func listing(_ key: ListingKey, session: AccountSession) -> FolderListing {
        if let existing = entries[key] {
            existing.session = session
            return existing
        }
        let listing = FolderListing(key: key, session: session)
        entries[key] = listing
        return listing
    }

    func existing(_ key: ListingKey) -> FolderListing? { entries[key] }

    /// Drops cached listings so the next visit lists again. `prefix` nil = the whole bucket.
    func invalidate(accountID: UUID, bucket: String? = nil, prefix: String? = nil) {
        for (key, listing) in entries where key.accountID == accountID
            && (bucket == nil || key.bucket == bucket)
            && (prefix == nil || key.folderPrefix == prefix) {
            listing.reset()
        }
    }

    /// Applies a local change to every cached listing of a folder (both normal and versions mode).
    func forEach(accountID: UUID, bucket: String, folderPrefix: String, _ body: (FolderListing) -> Void) {
        for (key, listing) in entries where key.accountID == accountID && key.bucket == bucket
            && key.folderPrefix == folderPrefix && key.startsWith.isEmpty {
            body(listing)
        }
    }
}

/// One folder's items, loaded page by page (never blocking the UI).
@MainActor @Observable
final class FolderListing {
    let key: ListingKey
    @ObservationIgnored weak var session: AccountSession?

    private(set) var folders: [String] = []
    private(set) var objects: [ListedObject] = []
    private(set) var versions: [S3ObjectVersion] = []
    private(set) var isComplete = false
    private(set) var isLoading = false
    private(set) var isLoadingAll = false
    private(set) var hasLoadedFirstPage = false
    /// Error of the first page (nothing loaded) or of a later page (items kept, footer shows Retry).
    private(set) var error: AppError?
    /// Bumped on every content change (drives table reloads and row caches).
    private(set) var revision = 0

    @ObservationIgnored private var continuationToken: String?
    @ObservationIgnored private var keyMarker: String?
    @ObservationIgnored private var versionIDMarker: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    init(key: ListingKey, session: AccountSession) {
        self.key = key
        self.session = session
    }

    /// Number of entries at this level (folders + objects, or folders + distinct keys in versions mode).
    var loadedCount: Int {
        if key.versions {
            var count = 0
            var last: String?
            for entry in versions where entry.key != last { count += 1; last = entry.key }
            return folders.count + count
        }
        return folders.count + objects.count
    }

    func ensureLoaded() {
        guard !hasLoadedFirstPage, task == nil, error == nil else { return }
        loadNextPage()
    }

    func loadNextPage() {
        guard !isComplete, task == nil else { return }
        startLoading(all: false)
    }

    func loadAll() {
        guard !isComplete else { return }
        if task != nil {
            isLoadingAll = true
            return
        }
        startLoading(all: true)
    }

    func stop() {
        task?.cancel()
        task = nil
        isLoading = false
        isLoadingAll = false
    }

    func retry() {
        error = nil
        if hasLoadedFirstPage { loadNextPage() } else { ensureLoaded() }
    }

    /// Forgets everything; the next `ensureLoaded` starts over.
    func reset() {
        stop()
        generation += 1
        folders = []
        objects = []
        versions = []
        isComplete = false
        hasLoadedFirstPage = false
        error = nil
        continuationToken = nil
        keyMarker = nil
        versionIDMarker = nil
        revision += 1
    }

    func reload() {
        reset()
        ensureLoaded()
    }

    private func startLoading(all: Bool) {
        guard let session else { return }
        isLoading = true
        isLoadingAll = all
        error = nil
        let generation = self.generation
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == generation {
                    self.task = nil
                    self.isLoading = false
                    self.isLoadingAll = false
                    if self.publishedCount != self.loadedCount {
                        self.publishedCount = self.loadedCount
                        self.revision += 1
                    }
                }
            }
            repeat {
                do {
                    let connection = try session.connection()
                    try await self.fetchPage(connection: connection, session: session, generation: generation)
                } catch is CancellationError {
                    return
                } catch {
                    guard self.generation == generation, !Task.isCancelled else { return }
                    self.error = session.appError(error)
                    self.revision += 1
                    AccessibilityNotification.Announcement(String(localized: "Couldn’t load items. \(self.error?.title ?? "")")).post()
                    return
                }
                if Task.isCancelled || self.generation != generation { return }
            } while self.isLoadingAll && !self.isComplete
        }
    }

    private func fetchPage(connection: Connection, session: AccountSession, generation: Int) async throws {
        let pageSize = AppSettings.listingPageSize
        if key.versions {
            let page = try await connection.client.listObjectVersions(
                bucket: key.bucket, prefix: key.listPrefix, delimiter: "/",
                keyMarker: keyMarker, versionIDMarker: versionIDMarker, maxKeys: pageSize)
            guard self.generation == generation else { return }
            folders.append(contentsOf: page.commonPrefixes)
            versions.append(contentsOf: page.entries.filter { $0.key != key.folderPrefix })
            keyMarker = page.nextKeyMarker
            versionIDMarker = page.nextVersionIDMarker
            isComplete = !page.isTruncated || (page.nextKeyMarker == nil && page.nextVersionIDMarker == nil)
            session.noteStorageClasses(page.entries.compactMap(\.storageClass))
        } else {
            let page = try await connection.client.listObjects(
                bucket: key.bucket, prefix: key.listPrefix, delimiter: "/",
                continuationToken: continuationToken, maxKeys: pageSize)
            guard self.generation == generation else { return }
            folders.append(contentsOf: page.commonPrefixes)
            // The folder's own marker object (`prefix/`) is not an item of the folder.
            objects.append(contentsOf: page.objects.filter { $0.key != key.folderPrefix }.map(ListedObject.init))
            continuationToken = page.nextContinuationToken
            isComplete = !page.isTruncated || page.nextContinuationToken == nil
            session.noteStorageClasses(page.objects.map(\.storageClass))
        }
        hasLoadedFirstPage = true
        if !isLoadingAll && !isComplete {
            // Spec 14.1 (review P2-17).
            AccessibilityNotification.Announcement(String(localized: "Loaded \(Format.count(loadedCount)) items, more available")).post()
        } else if isLoadingAll && isComplete {
            AccessibilityNotification.Announcement(String(localized: "Loaded all \(Format.count(loadedCount)) items")).post()
        }
        // While loading everything, publish at most ~3 times a second so 100k+ rows don't rebuild per page.
        let now = Date()
        if !isLoadingAll || isComplete || now.timeIntervalSince(lastPublished) > 0.35 {
            lastPublished = now
            revision += 1
            publishedCount = loadedCount
        }
    }

    @ObservationIgnored private var lastPublished = Date.distantPast
    /// Items count at the last published revision (status texts during Load All).
    private(set) var publishedCount = 0

    // MARK: Local edits (keep big listings without reloading)

    func insert(object: ListedObject) {
        guard !key.versions else { return reload() }
        if let index = objects.firstIndex(where: { $0.key == object.key }) {
            objects[index] = object
        } else {
            let index = objects.firstIndex { $0.key > object.key } ?? objects.count
            if index < objects.count || isComplete { objects.insert(object, at: index) }
        }
        revision += 1
    }

    func insert(folder prefix: String) {
        guard !key.versions else { return reload() }
        guard !folders.contains(prefix) else { return }
        let index = folders.firstIndex { $0 > prefix } ?? folders.count
        folders.insert(prefix, at: index)
        revision += 1
    }

    func remove(keys: Set<String>) {
        guard !key.versions else { return reload() }
        objects.removeAll { keys.contains($0.key) }
        folders.removeAll { keys.contains($0) }
        revision += 1
    }
}

/// An object row of a listing (app-side mirror of `S3Object`, which has no public initializer).
struct ListedObject: Hashable, Sendable {
    var key: String
    /// Last path segment, computed once.
    var name: String
    var size: Int64
    var lastModified: Date?
    var eTag: String?
    var storageClass: String

    init(key: String, size: Int64, lastModified: Date?, eTag: String?, storageClass: String) {
        self.key = key
        self.name = PathParser.lastSegment(key)
        self.size = size
        self.lastModified = lastModified
        self.eTag = eTag
        self.storageClass = storageClass
    }

    init(_ object: S3Object) {
        self.init(key: object.key, size: object.size, lastModified: object.lastModified, eTag: object.eTag,
                  storageClass: object.storageClass)
    }
}
