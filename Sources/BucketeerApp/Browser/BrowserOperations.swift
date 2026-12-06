import AppKit
import BucketeerAccounts
import BucketeerCore
import BucketeerTransfer
import SwiftUI
import UniformTypeIdentifiers

/// Objects copied with ⌘C (server-side copy on paste).
struct ObjectClipboard {
    var accountID: UUID
    var bucket: String
    var keys: [String]
    var folders: [String]
    @MainActor static var current: ObjectClipboard?
}

extension BrowserState {
    // MARK: Helpers

    private func activeConnection() -> Connection? {
        guard let session else { return nil }
        do { return try session.connection() } catch { show(error); return nil }
    }

    /// Registers an undo action; the handler runs on the main actor.
    func registerUndo(_ name: String, _ handler: @escaping @MainActor (BrowserState) -> Void) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { handler(target) }
        }
        undoManager.setActionName(name)
    }

    private func updateListings(bucket: String, folder: String, _ body: (FolderListing) -> Void) {
        guard let accountID = location?.accountID else { return }
        model.listings.forEach(accountID: accountID, bucket: bucket, folderPrefix: folder, body)
    }

    private static func directory(of key: String) -> String {
        guard let slash = key.lastIndex(of: "/") else { return "" }
        return String(key[...slash])
    }

    private func names(in listing: FolderListing?) -> Set<String> {
        guard let listing else { return [] }
        var names = Set(listing.objects.map { PathParser.lastSegment($0.key) })
        names.formUnion(listing.folders.map { PathParser.lastSegment($0) })
        return names
    }

    static func uniqueName(_ base: String, existing: Set<String>, isFolder: Bool = false, suffix: String = " 2") -> String {
        guard existing.contains(base) else { return base }
        let ext = isFolder ? "" : (base as NSString).pathExtension
        let stem = ext.isEmpty ? base : (base as NSString).deletingPathExtension
        var counter = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) \(counter)" : "\(stem) \(counter).\(ext)"
            if !existing.contains(candidate) { return candidate }
            counter += 1
        }
    }

    /// Server-side copy keeping metadata and encryption. Returns the new version ID, if any.
    @discardableResult
    func serverCopy(connection: Connection, bucket: String, key: String, versionID: String? = nil,
                    toBucket: String, toKey: String) async throws -> String? {
        try await connection.client.copyObjectPreservingAttributes(sourceBucket: bucket, sourceKey: key, sourceVersionID: versionID,
                                                                   bucket: toBucket, key: toKey).versionID
    }

    // MARK: Clipboard & URIs

    func copyS3URIs(_ items: [BrowserItem]) {
        guard let location else { return }
        let uris: [String]
        if items.isEmpty {
            uris = ["s3://\(location.bucket)/\(actionPrefix)"]
        } else {
            uris = items.map { "s3://\(location.bucket)/\($0.key)" }
        }
        writePasteboard(uris.joined(separator: "\n"))
    }

    func copyObjectURLs(_ items: [BrowserItem]) {
        guard let location, let session else { return }
        let endpoint = session.account.endpoint
        let keys = items.isEmpty ? [actionPrefix] : items.map(\.key)
        writePasteboard(keys.map { endpoint.url(bucket: location.bucket, key: $0).absoluteString }.joined(separator: "\n"))
    }

    func copyNames(_ items: [BrowserItem]) {
        writePasteboard(items.map(\.name).joined(separator: "\n"))
    }

    func copyVersionID(_ item: BrowserItem) {
        if let versionID = item.versionID { writePasteboard(versionID) }
    }

    func writePasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func copySelection() {
        guard let location else { return }
        let items = selectedItems.filter { $0.isFolder || $0.isObjectLike }
        guard !items.isEmpty else { return }
        ObjectClipboard.current = ObjectClipboard(accountID: location.accountID, bucket: location.bucket,
                                                  keys: items.filter { !$0.isFolder }.map(\.key),
                                                  folders: items.filter(\.isFolder).map(\.key))
        copyS3URIs(items)
    }

    var canPaste: Bool {
        location != nil && (ObjectClipboard.current != nil || FinderPasteboard.fileURLs(NSPasteboard.general) != nil)
    }

    /// ⌘V / ⌥⌘V (Move Item Here).
    func paste(move: Bool) {
        guard let target = actionLocation else { return }
        // Files copied in Finder: ⌘V = upload (keyboard equivalent of drag & drop, spec 12.4).
        if !move, let files = FinderPasteboard.fileURLs(NSPasteboard.general), !files.isEmpty {
            upload(files, options: UploadDefaults.effective(accountID: target.accountID, bucket: target.bucket), to: target)
            return
        }
        guard let clip = ObjectClipboard.current else { return }
        let sameFolder = clip.bucket == target.bucket && clip.accountID == target.accountID
            && clip.folders.isEmpty && clip.keys.allSatisfy { Self.directory(of: $0) == target.prefix }
        if !sameFolder {
            transferItems(accountID: clip.accountID, sourceBucket: clip.bucket, keys: clip.keys, folders: clip.folders,
                          to: target, move: move)
            if move { ObjectClipboard.current = nil }
            return
        }
        // Pasting into the same folder makes Finder-style “name copy” duplicates.
        guard let connection = activeConnection() else { return }
        var existing = names(in: currentListing)
        var pairs: [(from: String, to: String)] = []
        for key in clip.keys {
            let destinationKey: String
            if clip.bucket == target.bucket && Self.directory(of: key) == target.prefix {
                if move { continue }
                destinationKey = target.prefix + Self.uniqueName(Self.copyName(PathParser.lastSegment(key)), existing: existing)
            } else {
                // Conflict sheet (spec 5.5) arrives with the transfer engine; until then keep both.
                destinationKey = target.prefix + Self.uniqueName(PathParser.lastSegment(key), existing: existing)
            }
            existing.insert(PathParser.lastSegment(destinationKey))
            pairs.append((key, destinationKey))
        }
        guard !pairs.isEmpty else { return }
        Task {
            do {
                for pair in pairs {
                    try await serverCopy(connection: connection, bucket: clip.bucket, key: pair.from,
                                         toBucket: target.bucket, toKey: pair.to)
                }
                if move {
                    _ = try await deleteKeys(connection: connection, bucket: clip.bucket, keys: pairs.map(\.from), versioned: false)
                    for pair in pairs {
                        updateListings(bucket: clip.bucket, folder: Self.directory(of: pair.from)) { $0.remove(keys: [pair.from]) }
                    }
                    ObjectClipboard.current = nil
                }
                updateListings(bucket: target.bucket, folder: target.prefix) { $0.reload() }
                let count = pairs.count
                let name = count == 1 ? String(localized: "“\(PathParser.lastSegment(pairs[0].to))”") : String(localized: "\(count) Items")
                registerUndo(move ? String(localized: "Move of \(name)") : String(localized: "Copy of \(name)")) { browser in
                    browser.undoCopy(pairs: pairs, sourceBucket: clip.bucket, targetBucket: target.bucket, move: move)
                }
            } catch {
                show(error)
                updateListings(bucket: target.bucket, folder: target.prefix) { $0.reload() }
            }
        }
    }

    private func undoCopy(pairs: [(from: String, to: String)], sourceBucket: String, targetBucket: String, move: Bool) {
        guard let connection = activeConnection() else { return }
        Task {
            do {
                if move {
                    for pair in pairs {
                        try await serverCopy(connection: connection, bucket: targetBucket, key: pair.to,
                                             toBucket: sourceBucket, toKey: pair.from)
                    }
                }
                _ = try await deleteKeys(connection: connection, bucket: targetBucket, keys: pairs.map(\.to), versioned: false)
                if let accountID = location?.accountID {
                    model.listings.invalidate(accountID: accountID, bucket: targetBucket)
                }
                refresh()
            } catch {
                show(error)
            }
        }
    }

    static func copyName(_ name: String) -> String {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty else { return name + " copy" }
        return (name as NSString).deletingPathExtension + " copy." + ext
    }

    /// ⌘D — copy next to the original with “ copy”.
    func duplicate(_ items: [BrowserItem]) {
        guard let location, let connection = activeConnection() else { return }
        let objects = items.filter { $0.kind == .object || $0.kind == .versionGroup }
        guard !objects.isEmpty else {
            if items.contains(where: \.isFolder) {
                errorAlert = AppError(title: String(localized: "Folders Can’t Be Duplicated Here"),
                                      message: String(localized: "Use Copy and Paste; folders are copied as a job in Transfers."))
            }
            return
        }
        var existing = names(in: currentListing)
        var created: [String] = []
        Task {
            do {
                for item in objects {
                    let name = Self.uniqueName(Self.copyName(item.name), existing: existing)
                    existing.insert(name)
                    let newKey = Self.directory(of: item.key) + name
                    try await serverCopy(connection: connection, bucket: location.bucket, key: item.key,
                                         toBucket: location.bucket, toKey: newKey)
                    created.append(newKey)
                    let object = ListedObject(key: newKey, size: item.size ?? 0, lastModified: Date(), eTag: item.eTag,
                                          storageClass: item.storageClass ?? "STANDARD")
                    updateListings(bucket: location.bucket, folder: Self.directory(of: newKey)) { $0.insert(object: object) }
                }
                selection = Set(created.map { "o:" + $0 })
                let createdKeys = created
                registerUndo(String(localized: "Duplicate")) { browser in
                    browser.deleteSilently(keys: createdKeys, bucket: location.bucket)
                }
            } catch {
                show(error)
            }
        }
    }

    /// Removes objects created by an operation being undone.
    private func deleteSilently(keys: [String], bucket: String) {
        guard let connection = activeConnection() else { return }
        Task {
            do {
                _ = try await deleteKeys(connection: connection, bucket: bucket, keys: keys, versioned: false)
                for key in keys {
                    updateListings(bucket: bucket, folder: Self.directory(of: key)) { $0.remove(keys: [key]) }
                }
            } catch {
                show(error)
            }
        }
    }

    // MARK: New folder

    func newFolder() {
        guard let target = actionLocation else { return }
        let name = Self.uniqueName(String(localized: "untitled folder"), existing: names(in: currentListing), isFolder: true)
        let prefix = target.prefix + name + "/"
        let createMarker = AppSettings.createFolderMarkers
        Task {
            do {
                if createMarker, let connection = activeConnection() {
                    try await connection.client.putObject(bucket: target.bucket, key: prefix, data: Data())
                }
                updateListings(bucket: target.bucket, folder: target.prefix) { $0.insert(folder: prefix) }
                selection = ["d:" + prefix]
                renameRequest = "d:" + prefix
                registerUndo(String(localized: "New Folder")) { browser in
                    browser.deleteSilently(keys: createMarker ? [prefix] : [], bucket: target.bucket)
                    browser.updateListings(bucket: target.bucket, folder: target.prefix) { $0.remove(keys: [prefix]) }
                }
            } catch {
                show(error)
            }
        }
    }

    // MARK: Rename

    func beginRename() {
        guard selection.count == 1, let item = selectedItems.first, item.isFolder || item.kind == .object else { return }
        renameRequest = item.id
    }

    func rename(_ item: BrowserItem, to rawName: String) {
        guard let location else { return }
        let newName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, newName != item.name else { return }
        if newName.contains("\0") { return }
        let directory = item.isFolder ? PathParser.parent(of: item.key) : Self.directory(of: item.key)
        if names(in: listing(prefix: directory)).contains(newName) {
            errorAlert = AppError(title: String(localized: "The Name “\(newName)” Is Already Taken"),
                                  message: String(localized: "Choose a different name."))
            return
        }
        guard let connection = activeConnection() else { return }
        if item.isFolder {
            renameFolder(item, to: directory + newName + "/", connection: connection)
            return
        }
        if (item.size ?? 0) > S3Client.maximumPartSize {
            runRename(accountID: location.accountID, bucket: location.bucket, from: item.key, to: directory + newName,
                      preconfirmed: false)
            return
        }
        let newKey = directory + newName
        performObjectRename(bucket: location.bucket, from: item.key, to: newKey, connection: connection, item: item)
    }

    private func performObjectRename(bucket: String, from: String, to: String, connection: Connection, item: BrowserItem?) {
        Task {
            do {
                try await serverCopy(connection: connection, bucket: bucket, key: from, toBucket: bucket, toKey: to)
                try await connection.client.deleteObject(bucket: bucket, key: from)
                updateListings(bucket: bucket, folder: Self.directory(of: from)) { $0.remove(keys: [from]) }
                let object = ListedObject(key: to, size: item?.size ?? 0, lastModified: Date(), eTag: item?.eTag,
                                      storageClass: item?.storageClass ?? "STANDARD")
                updateListings(bucket: bucket, folder: Self.directory(of: to)) { $0.insert(object: object) }
                if Self.directory(of: to) == actionPrefix { selection = ["o:" + to] }
                registerUndo(String(localized: "Rename of “\(PathParser.lastSegment(from))”")) { browser in
                    browser.performObjectRename(bucket: bucket, from: to, to: from, connection: connection, item: item)
                }
            } catch {
                show(error)
            }
        }
    }

    private func renameFolder(_ item: BrowserItem, to newPrefix: String, connection: Connection) {
        guard let location else { return }
        let counter = ItemCounter(keyLimit: 1000)
        counter.start(connection: connection, bucket: location.bucket, prefixes: [item.key], objects: [])
        let bucket = location.bucket
        let operation = OperationConfirmation(kind: .renameFolder(from: item.key, to: newPrefix), counter: counter,
                                              folderCount: 1, objectCount: 0, singleName: item.name,
                                              bucket: bucket) { [weak self] op in
            self?.executeFolderRename(op: op, bucket: bucket, from: item.key, to: newPrefix, connection: connection)
        }
        Task {
            // A folder with at most its own marker renames without asking.
            let large = await counter.waitForDecision()
            if !large, counter.isComplete, counter.objects <= 1, counter.keys.allSatisfy({ $0.key == item.key }) {
                executeFolderRename(op: operation, bucket: bucket, from: item.key, to: newPrefix, connection: connection)
            } else {
                sheet = .operation(operation)
            }
        }
    }

    private func executeFolderRename(op: OperationConfirmation, bucket: String, from: String, to: String, connection: Connection) {
        guard let accountID = location?.accountID else { return }
        op.counter.cancel()
        // Copy + delete of every object runs as a job in Transfers (pausable, resumable, conflict sheet).
        runRename(accountID: accountID, bucket: bucket, from: from, to: to, preconfirmed: op.isLarge)
    }

    /// Renames a folder or a large object through the transfer engine; undoable once it finished.
    func runRename(accountID: UUID, bucket: String, from: String, to: String, preconfirmed: Bool) {
        Task {
            do {
                let id = try await model.transfers.run(.rename(accountID: accountID, bucket: bucket, from: from, to: to),
                                                       preconfirmed: preconfirmed)
                guard let result = await model.transfers.waitUntilSettled(id), result.state == .completed,
                      result.failedItems == 0, result.completedItems > 0 else { return }
                let parent = PathParser.parent(of: from)
                if parent == actionPrefix, location?.bucket == bucket {
                    let id = to.hasSuffix("/") ? "d:" + to : "o:" + to
                    try? await Task.sleep(for: .milliseconds(500))
                    selection = [id]
                }
                registerUndo(String(localized: "Rename of “\(PathParser.lastSegment(from))”")) { browser in
                    browser.runRename(accountID: accountID, bucket: bucket, from: to, to: from, preconfirmed: true)
                }
            } catch {
                show(error)
            }
        }
    }

    // MARK: Delete

    /// ⌘⌫ — rules from spec 5.1.
    func delete(_ items: [BrowserItem]) {
        guard let location, let connection = activeConnection() else { return }
        let items = items.filter { $0.kind != .footer }
        guard !items.isEmpty else { return }
        if showVersions, items.allSatisfy({ $0.kind == .version || $0.kind == .deleteMarker }) {
            deleteVersionsPermanently(items)
            return
        }
        let folders = items.filter(\.isFolder)
        let objects = items.filter { $0.kind == .object || $0.kind == .versionGroup }
        let versioned = isVersioned
        let confirmAlways = AppSettings.alwaysConfirmDeletes
        let counter = ItemCounter(keyLimit: 5000)
        counter.start(connection: connection, bucket: location.bucket, prefixes: folders.map(\.key),
                      objects: objects.map { ($0.key, $0.size ?? 0) })
        let operation = OperationConfirmation(kind: .delete(irreversible: !versioned), counter: counter,
                                              folderCount: folders.count, objectCount: objects.count,
                                              singleName: items.count == 1 ? items[0].name : nil,
                                              bucket: location.bucket) { [weak self] op in
            self?.executeDelete(op: op, folders: folders.map(\.key), objects: objects.map(\.key), connection: connection,
                                bucket: location.bucket, versioned: versioned, label: items.count == 1 ? items[0].name : nil)
        }
        if versioned && !confirmAlways {
            Task {
                if await counter.waitForDecision() {
                    sheet = .operation(operation)
                } else {
                    operation.perform(operation)
                }
            }
        } else {
            sheet = .operation(operation)
        }
    }

    private func executeDelete(op: OperationConfirmation, folders: [String], objects: [String], connection: Connection,
                               bucket: String, versioned: Bool, label: String?) {
        guard let accountID = location?.accountID else { return }
        let counter = op.counter
        // Recursive deletes run in Transfers (batched DeleteObjects, can be stopped — spec 5.1). Small deletes in a
        // versioned bucket stay inline so ⌘Z can remove the delete markers.
        if !counter.isComplete || counter.keysTruncated || counter.objects > 5000 || (!folders.isEmpty && !versioned) {
            counter.cancel()
            let job = BackgroundJob.delete(accountID: accountID, bucket: bucket, keys: objects, prefixes: folders)
            Task {
                do {
                    try await model.transfers.run(job, preconfirmed: op.isLarge)
                    selection = []
                } catch {
                    show(error)
                }
            }
            return
        }
        let keys = counter.keys.map(\.key)
        Task {
            do {
                let result = try await deleteKeys(connection: connection, bucket: bucket, keys: keys, versioned: versioned)
                let failed = Set(result.errors.map(\.key))
                let removed = keys.filter { !failed.contains($0) }
                var byFolder: [String: Set<String>] = [:]
                for key in removed { byFolder[Self.directory(of: key), default: []].insert(key) }
                for folder in folders { byFolder[PathParser.parent(of: folder), default: []].insert(folder) }
                for (folder, keys) in byFolder { updateListings(bucket: bucket, folder: folder) { $0.remove(keys: keys) } }
                for folder in folders { model.listings.invalidate(accountID: accountID, bucket: bucket, prefix: folder) }
                if showVersions { currentListing?.reload() }
                selection = []

                if !result.errors.isEmpty {
                    if keys.count == 1, let first = result.errors.first {
                        errorAlert = AppError.from(RawS3Error(operation: "DeleteObjects", statusCode: 200, code: first.code,
                                                              message: first.message, requestID: nil, rawBody: ""),
                                                   host: connection.host, accountName: connection.accountName)
                    } else {
                        errorAlert = AppError(title: String(localized: "Some Items Couldn’t Be Deleted"),
                                              message: String(localized: "\(result.errors.count) of \(keys.count) items couldn’t be deleted."),
                                              details: result.errors.prefix(50).map { "\($0.key): \($0.code) \($0.message)" }.joined(separator: "\n"))
                    }
                }
                let name = label.map { String(localized: "“\($0)”") } ?? String(localized: "\(removed.count) Items")
                let markers = result.deleted.compactMap { entry -> S3ObjectIdentifier? in
                    guard entry.deleteMarker, let marker = entry.deleteMarkerVersionID else { return nil }
                    return S3ObjectIdentifier(key: entry.key, versionID: marker)
                }
                // Spec 14.1 (review P2-17): the result is announced, also for a single item.
                AccessibilityNotification.Announcement(removed.count == 1 ? String(localized: "Deleted \(name)")
                                                       : String(localized: "Deleted \(removed.count) items")).post()
                if versioned && !markers.isEmpty {
                    showToast(removed.count == 1 ? String(localized: "Deleted \(name)") : String(localized: "Deleted \(removed.count) items"),
                              canUndo: true)
                    registerUndo(String(localized: "Delete of \(name)")) { browser in
                        browser.undoDelete(markers: markers, bucket: bucket, connection: connection)
                    }
                }
            } catch {
                show(error)
            }
        }
    }

    /// Removes the delete markers created by a versioned delete.
    private func undoDelete(markers: [S3ObjectIdentifier], bucket: String, connection: Connection) {
        guard let accountID = location?.accountID else { return }
        Task {
            do {
                let result = try await connection.client.deleteObjects(bucket: bucket, objects: markers, quiet: true)
                if !result.errors.isEmpty {
                    errorAlert = AppError(title: String(localized: "Undo Couldn’t Restore Everything"),
                                          message: String(localized: "\(result.errors.count) items were changed on the server since they were deleted."),
                                          details: result.errors.map { "\($0.key): \($0.code)" }.joined(separator: "\n"))
                }
                model.listings.invalidate(accountID: accountID, bucket: bucket)
                currentListing?.ensureLoaded()
                toast = nil
            } catch {
                show(error)
            }
        }
    }

    struct DeleteOutcome {
        struct Deleted { var key: String; var deleteMarker: Bool; var deleteMarkerVersionID: String? }
        struct Failure { var key: String; var code: String; var message: String }
        var deleted: [Deleted] = []
        var errors: [Failure] = []
    }

    /// DeleteObjects in batches; falls back to single deletes when the server doesn't implement it (spec 13.5).
    func deleteKeys(connection: Connection, bucket: String, keys: [String], versioned: Bool) async throws -> DeleteOutcome {
        guard !keys.isEmpty else { return DeleteOutcome() }
        let identifiers = keys.map { S3ObjectIdentifier(key: $0) }
        do {
            let result = try await connection.client.deleteObjects(bucket: bucket, objects: identifiers, quiet: !versioned)
            return DeleteOutcome(
                deleted: result.deleted.map { .init(key: $0.key, deleteMarker: $0.deleteMarker, deleteMarkerVersionID: $0.deleteMarkerVersionID) },
                errors: result.errors.map { .init(key: $0.key, code: $0.code, message: $0.message) })
        } catch let error as S3ServiceError where error.isNotImplemented {
            var result = DeleteOutcome()
            for key in keys {
                do {
                    try await connection.client.deleteObject(bucket: bucket, key: key)
                    result.deleted.append(.init(key: key, deleteMarker: false, deleteMarkerVersionID: nil))
                } catch let error as S3ServiceError {
                    result.errors.append(.init(key: key, code: error.code, message: error.message))
                }
            }
            return result
        }
    }

    // MARK: Versions

    func restoreVersion(_ item: BrowserItem) {
        guard let location, item.kind == .version, let versionID = item.versionID, let connection = activeConnection() else { return }
        Task {
            do {
                let newVersion = try await serverCopy(connection: connection, bucket: location.bucket, key: item.key,
                                                      versionID: versionID, toBucket: location.bucket, toKey: item.key)
                currentListing?.reload()
                model.listings.invalidate(accountID: location.accountID, bucket: location.bucket, prefix: Self.directory(of: item.key))
                if let newVersion {
                    registerUndo(String(localized: "Restore of “\(item.name)”")) { browser in
                        Task {
                            do {
                                try await connection.client.deleteObject(bucket: location.bucket, key: item.key, versionID: newVersion)
                                browser.currentListing?.reload()
                            } catch { browser.show(error) }
                        }
                    }
                }
            } catch {
                show(error)
            }
        }
    }

    func removeDeleteMarker(_ item: BrowserItem) {
        guard let location, item.kind == .deleteMarker, let versionID = item.versionID,
              let connection = activeConnection() else { return }
        Task {
            do {
                try await connection.client.deleteObject(bucket: location.bucket, key: item.key, versionID: versionID)
                currentListing?.reload()
                model.listings.invalidate(accountID: location.accountID, bucket: location.bucket, prefix: Self.directory(of: item.key))
                registerUndo(String(localized: "Undelete of “\(item.name)”")) { browser in
                    Task {
                        do {
                            try await connection.client.deleteObject(bucket: location.bucket, key: item.key)
                            browser.currentListing?.reload()
                        } catch { browser.show(error) }
                    }
                }
            } catch {
                show(error)
            }
        }
    }

    /// ⌥⌘⌫ in versions mode — always asks.
    func deleteVersionsPermanently(_ items: [BrowserItem]) {
        guard let location, let connection = activeConnection() else { return }
        let versions = items.filter { ($0.kind == .version || $0.kind == .deleteMarker) && $0.versionID != nil }
        guard !versions.isEmpty else { return }
        let title: String
        let message: String
        if versions.count == 1 {
            let item = versions[0]
            title = item.kind == .deleteMarker
                ? String(localized: "Permanently delete this delete marker of “\(item.name)”?")
                : String(localized: "Permanently delete this version of “\(item.name)”?")
            message = String(localized: "Version from \(Format.date(item.lastModified)) will be removed. You can’t undo this action.")
        } else {
            title = String(localized: "Permanently delete \(versions.count) versions?")
            message = String(localized: "The selected versions will be removed. You can’t undo this action.")
        }
        alert = ConfirmationAlert(title: title, message: message,
                                  confirmTitle: versions.count == 1 ? String(localized: "Delete Version") : String(localized: "Delete Versions"),
                                  isDestructive: true) { [weak self] in
            Task {
                do {
                    let result = try await connection.client.deleteObjects(
                        bucket: location.bucket,
                        objects: versions.map { S3ObjectIdentifier(key: $0.key, versionID: $0.versionID) }, quiet: true)
                    if let first = result.errors.first {
                        self?.errorAlert = AppError(title: String(localized: "Version Couldn’t Be Deleted"),
                                                    message: "\(first.message) (\(first.code))")
                    }
                    self?.currentListing?.reload()
                    self?.model.listings.invalidate(accountID: location.accountID, bucket: location.bucket)
                } catch {
                    self?.show(error)
                }
            }
        }
    }

    /// ⌥⌘⌫ outside versions mode on an object — asks with the number of versions.
    func deleteAllVersions(_ item: BrowserItem) {
        guard let location, item.kind == .object || item.kind == .versionGroup, let connection = activeConnection() else { return }
        Task {
            do {
                var all: [S3ObjectVersion] = []
                var keyMarker: String?, versionMarker: String?
                repeat {
                    let page = try await connection.client.listObjectVersions(
                        bucket: location.bucket, prefix: item.key, delimiter: nil,
                        keyMarker: keyMarker, versionIDMarker: versionMarker)
                    all += page.entries.filter { $0.key == item.key }
                    keyMarker = page.nextKeyMarker
                    versionMarker = page.nextVersionIDMarker
                    if !page.isTruncated { break }
                } while keyMarker != nil
                let versions = all
                alert = ConfirmationAlert(
                    title: String(localized: "Delete all \(versions.count) versions of “\(item.name)”?"),
                    message: String(localized: "Every version and delete marker of this object will be removed permanently. You can’t undo this action."),
                    confirmTitle: String(localized: "Delete All Versions"), isDestructive: true) { [weak self] in
                    Task {
                        do {
                            _ = try await connection.client.deleteObjects(
                                bucket: location.bucket,
                                objects: versions.map { S3ObjectIdentifier(key: $0.key, versionID: $0.versionID) })
                            self?.model.listings.invalidate(accountID: location.accountID, bucket: location.bucket)
                            self?.currentListing?.ensureLoaded()
                        } catch { self?.show(error) }
                    }
                }
            } catch {
                show(error)
            }
        }
    }

    // MARK: Transfers

    /// Copy or move keys and folders into `target` as a job in Transfers (conflict sheet, large-operation sheet).
    /// Undoable once the job finished (spec 5.6): a copy deletes what it created, a move moves everything back.
    func transferItems(accountID: UUID, sourceBucket: String, keys: [String], folders: [String], to target: Location, move: Bool) {
        // Moving into the folder an item already is in does nothing; a folder can't go into itself.
        let keys = keys.filter { !(move && sourceBucket == target.bucket && Self.directory(of: $0) == target.prefix) }
        let folders = folders.filter { folder in
            !(sourceBucket == target.bucket && (target.prefix.hasPrefix(folder) || (move && PathParser.parent(of: folder) == target.prefix)))
        }
        guard !keys.isEmpty || !folders.isEmpty else { return }
        let job = BackgroundJob.copy(accountID: accountID, sourceBucket: sourceBucket, keys: keys, prefixes: folders,
                                     destination: target, move: move)
        let count = keys.count + folders.count
        let name = count == 1 ? String(localized: "“\(PathParser.lastSegment(keys.first ?? folders[0]))”") : String(localized: "\(count) Items")
        Task {
            do {
                let id = try await model.transfers.run(job, preconfirmed: false)
                guard let result = await model.transfers.waitUntilSettled(id), result.state == .completed,
                      result.completedItems > 0 else { return }
                let pairs = await model.transfers.items(of: id).compactMap { snapshot -> (from: String, to: String)? in
                    guard snapshot.item.state == .completed, let from = snapshot.item.sourceKey,
                          let to = snapshot.item.destinationKey else { return nil }
                    return (from, to)
                }
                registerUndo(move ? String(localized: "Move of \(name)") : String(localized: "Copy of \(name)")) { browser in
                    browser.undoTransfer(accountID: accountID, pairs: pairs, sourceBucket: sourceBucket,
                                         targetBucket: target.bucket, move: move)
                }
            } catch {
                show(error)
            }
        }
    }

    private func undoTransfer(accountID: UUID, pairs: [(from: String, to: String)], sourceBucket: String,
                              targetBucket: String, move: Bool) {
        Task {
            do {
                if move {
                    let entries = pairs.map { CopyEntry(source: .object($0.to), destination: $0.from) }
                    try await model.transfers.copyEntries(entries, accountID: accountID, fromBucket: targetBucket,
                                                         toBucket: sourceBucket, move: true)
                } else {
                    try await model.transfers.run(.delete(accountID: accountID, bucket: targetBucket, keys: pairs.map(\.to),
                                                          prefixes: []), preconfirmed: true)
                }
            } catch {
                show(error)
            }
        }
    }

    /// Drops from Finder or File ▸ Upload into a folder. ⌥ while dropping asks for upload options (spec 6.6).
    func upload(_ urls: [URL], options: UploadOptions?, to target: Location? = nil) {
        guard let target = target ?? actionLocation else { return }
        Task { await model.transfers.upload(files: urls, to: target, options: options) }
    }

    func uploadWithOptions(_ urls: [URL], to target: Location? = nil) {
        uploadTarget = target
        sheet = .uploadOptions(urls)
    }

    /// ⇧⌘D — Download / Download This Version (spec 6.6, 7.3). Folders download recursively.
    func download(_ items: [BrowserItem], to folder: URL? = nil) {
        guard let location else { return }
        let items = items.filter { item in
            switch item.kind {
            case .folder, .object, .version: true
            case .versionGroup: !item.isDeleted
            case .deleteMarker, .footer: false
            }
        }
        guard !items.isEmpty else { return }
        if items.count == 1, items[0].isArchived {
            sheet = .archived(items[0])
            return
        }
        if folder == nil, UserDefaults.standard.string(forKey: SettingsKey.saveDownloadsTo) == "ask" {
            downloadTo(items)
            return
        }
        // Archived objects can't be downloaded: skipped and reported together (spec 4.1).
        let archived = items.filter(\.isArchived)
        let wanted = items.filter { !$0.isArchived }
        let versions = wanted.filter { $0.kind == .version }
        let objects = wanted.filter { $0.kind == .object || $0.kind == .versionGroup }.map(\.key)
        let folders = wanted.filter(\.isFolder).map(\.key)
        let destination: DownloadDestination = folder.map { .folder($0) } ?? .settingsDefault
        Task {
            do {
                for version in versions {
                    let base = (version.name as NSString).deletingPathExtension, ext = (version.name as NSString).pathExtension
                    let stamp = Format.versionStamp(version.lastModified)
                    let request = DownloadRequest(accountID: location.accountID, bucket: location.bucket, key: version.key,
                                                  versionID: version.versionID,
                                                  fileNameOverride: ext.isEmpty ? "\(base) (\(stamp))" : "\(base) (\(stamp)).\(ext)",
                                                  size: version.size)
                    try await model.transfers.downloadVersion(request, to: destination)
                }
                if !objects.isEmpty || !folders.isEmpty {
                    try await model.transfers.download(accountID: location.accountID, bucket: location.bucket, keys: objects,
                                                       prefixes: folders, to: destination)
                }
                if !archived.isEmpty {
                    showToast(archived.count == 1 ? String(localized: "1 archived item was skipped")
                                                  : String(localized: "\(archived.count) archived items were skipped"), canUndo: false)
                }
            } catch {
                show(error)
            }
        }
    }

    /// ⌥⇧⌘D — asks for a folder; the grant is remembered (spec 6.6).
    func downloadTo(_ items: [BrowserItem]) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Download")
        panel.message = String(localized: "Choose where to save the downloaded items.")
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            try? self.model.grantFolder(url, purpose: .downloads)
            self.download(items, to: url)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { handler(panel.runModal()) }
    }

    /// ⌘U / ⌥⌘U.
    func chooseFilesToUpload(withOptions: Bool) {
        guard let target = actionLocation else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Upload")
        panel.message = String(localized: "Choose files to upload to “\(target.prefix.isEmpty ? target.bucket : PathParser.lastSegment(target.prefix))”.")
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let self else { return }
            let urls = panel.urls
            if withOptions {
                self.uploadWithOptions(urls, to: target)
            } else {
                self.upload(urls, options: UploadDefaults.effective(accountID: target.accountID, bucket: target.bucket), to: target)
            }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { handler(panel.runModal()) }
    }

    // MARK: Calculate size

    func calculateSize(_ item: BrowserItem?) {
        guard let location, let connection = activeConnection() else { return }
        let prefix = item?.key ?? actionPrefix
        folderSizes[prefix]?.cancel()
        let counter = ItemCounter(keyLimit: 0)
        counter.start(connection: connection, bucket: location.bucket, prefixes: [prefix], objects: [])
        folderSizes[prefix] = counter
        showInspector = true
        inspectorTab = .info
    }

    // MARK: Buckets

    func createBucket(accountID: UUID, name: String, region: String, enableVersioning: Bool) async throws {
        guard let session = model.session(accountID) else { return }
        var account = session.account
        let regionValue = region.trimmingCharacters(in: .whitespaces)
        if !regionValue.isEmpty { account.region = regionValue }
        // Use a client bound to the requested region so LocationConstraint matches.
        let made = AccountTransportFactory.make(for: account)
        let provider = try model.credentialsResolver(stsTransport: made.transport).provider(for: account)
        let client = S3Client(endpoint: account.endpoint, credentials: provider, transport: made.transport)
        do {
            try await client.createBucket(name)
            if enableVersioning { try await client.putBucketVersioning(bucket: name, enabled: true) }
        } catch {
            throw AppError.from(error, host: session.hostLabel, accountName: account.name, trust: made.trust)
        }
        if !session.listedBuckets.contains(name) { session.listedBuckets.append(name) }
        if enableVersioning { session.versioning[name] = .enabled }
        openBucket(BucketRef(accountID: accountID, bucket: name))
    }

    func deleteBucket(_ ref: BucketRef) async throws {
        guard let session = model.session(ref.accountID) else { return }
        let connection = try session.connection()
        do {
            try await connection.client.deleteBucket(ref.bucket)
        } catch {
            throw connection.appError(error)
        }
        session.removeBucketFromSidebar(ref.bucket)
        model.favorites.removeAll { $0.location.accountID == ref.accountID && $0.location.bucket == ref.bucket }
        if location?.bucket == ref.bucket && location?.accountID == ref.accountID {
            clearLocation()
        }
    }
}
