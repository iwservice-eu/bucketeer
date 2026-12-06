import BucketeerCore
import Foundation

/// Counts objects and bytes under prefixes by listing (spec 5.1 “Counting items…”, 5.7 estimates,
/// File ▸ Calculate Size). Collects the keys while the count is small so the operation can run inline.
@MainActor @Observable
final class ItemCounter: Identifiable {
    let id = UUID()
    private(set) var objects = 0
    private(set) var bytes: Int64 = 0
    private(set) var isComplete = false
    private(set) var error: AppError?
    /// Keys found (only while `objects <= keyLimit`).
    private(set) var keys: [S3ObjectIdentifier] = []
    private(set) var keysTruncated = false
    /// Largest single object (for multipart copy estimates).
    private(set) var largeObjects = 0
    let keyLimit: Int
    @ObservationIgnored private var task: Task<Void, Never>?

    init(keyLimit: Int = 10_000) { self.keyLimit = keyLimit }

    /// Starts counting `prefixes` recursively, plus already known `objects`.
    func start(connection: Connection, bucket: String, prefixes: [String], objects known: [(key: String, size: Int64)]) {
        for object in known { add(key: object.key, size: object.size) }
        guard !prefixes.isEmpty else {
            isComplete = true
            return
        }
        task = Task { [weak self] in
            for prefix in prefixes {
                var token: String?
                repeat {
                    guard let self, !Task.isCancelled else { return }
                    do {
                        let page = try await connection.client.listObjects(bucket: bucket, prefix: prefix, delimiter: nil,
                                                                           continuationToken: token, maxKeys: 1000)
                        for object in page.objects { self.add(key: object.key, size: object.size) }
                        token = page.nextContinuationToken
                        if !page.isTruncated { token = nil }
                    } catch {
                        if !(error is CancellationError) { self.error = connection.appError(error) }
                        return
                    }
                } while token != nil
            }
            self?.isComplete = true
        }
    }

    private func add(key: String, size: Int64) {
        objects += 1
        bytes += size
        if size > S3Client.maximumPartSize { largeObjects += 1 }
        if objects <= keyLimit {
            keys.append(S3ObjectIdentifier(key: key))
        } else if !keysTruncated {
            keysTruncated = true
            keys = []
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    /// Waits until counting finishes or the count crosses the large-operation threshold.
    /// Returns true when it is a large operation.
    func waitForDecision() async -> Bool {
        while !isComplete && error == nil && !exceedsThreshold {
            try? await Task.sleep(for: .milliseconds(100))
            if Task.isCancelled { break }
        }
        return exceedsThreshold
    }

    var exceedsThreshold: Bool {
        objects >= AppSettings.largeOperationObjects || bytes >= AppSettings.largeOperationBytes
    }
}

/// Operations that show the confirmation / large-operation sheet (spec 5.1, 5.2, 5.7).
@MainActor @Observable
final class OperationConfirmation: Identifiable {
    enum Kind {
        case delete(irreversible: Bool)
        case renameFolder(from: String, to: String)
        case copy
        case move
        case download
    }

    let id = UUID()
    let kind: Kind
    let counter: ItemCounter
    /// Items picked by the user (for the title).
    let folderCount: Int
    let objectCount: Int
    let singleName: String?
    let bucket: String
    let perform: @MainActor (OperationConfirmation) -> Void

    init(kind: Kind, counter: ItemCounter, folderCount: Int, objectCount: Int, singleName: String?, bucket: String,
         perform: @escaping @MainActor (OperationConfirmation) -> Void) {
        self.kind = kind
        self.counter = counter
        self.folderCount = folderCount
        self.objectCount = objectCount
        self.singleName = singleName
        self.bucket = bucket
        self.perform = perform
    }

    var isLarge: Bool { counter.exceedsThreshold }

    var isIrreversible: Bool {
        switch kind {
        case .delete(let irreversible): irreversible
        case .renameFolder, .move: false
        case .copy, .download: false
        }
    }

    var verb: String {
        switch kind {
        case .delete: String(localized: "Delete")
        case .renameFolder: String(localized: "Rename")
        case .copy: String(localized: "Copy")
        case .move: String(localized: "Move")
        case .download: String(localized: "Download")
        }
    }

    var title: String {
        switch kind {
        case .delete:
            if let singleName, folderCount == 0, objectCount == 1 {
                return String(localized: "Delete “\(singleName)”?")
            }
            if folderCount > 0 {
                let objects = counter.isComplete ? Format.count(counter.objects - objectCount) : "…"
                let folders = folderCount == 1 ? String(localized: "1 folder") : String(localized: "\(folderCount) folders")
                return String(localized: "Delete \(folders) and \(objects) objects from “\(bucket)”?")
            }
            return String(localized: "Delete \(Format.count(objectCount)) objects from “\(bucket)”?")
        case .renameFolder(let from, let to):
            return String(localized: "Rename folder “\(PathParser.lastSegment(from))” to “\(PathParser.lastSegment(to))”?")
        case .copy:
            return String(localized: "Copy \(Format.count(max(counter.objects, objectCount))) objects?")
        case .move:
            return String(localized: "Move \(Format.count(max(counter.objects, objectCount))) objects?")
        case .download:
            return String(localized: "Download \(Format.count(max(counter.objects, objectCount))) objects?")
        }
    }

    var explanation: String {
        switch kind {
        case .delete(let irreversible):
            if isLarge {
                return irreversible
                    ? String(localized: "This is a large operation. This bucket isn’t versioned. Deleted objects can’t be recovered.")
                    : String(localized: "This is a large operation. Deleting adds delete markers; you can restore the objects from their versions.")
            }
            if irreversible { return String(localized: "This bucket isn’t versioned. Deleted objects can’t be recovered.") }
            return String(localized: "You can restore it from its versions.")
        case .renameFolder:
            if isLarge {
                return String(localized: "This is a large operation. S3 renames a folder by copying every object and deleting the original. If it’s interrupted, some objects stay under the old name.")
            }
            let count = counter.isComplete ? Format.count(counter.objects) : "…"
            return String(localized: "S3 renames a folder by copying its \(count) objects and deleting the originals. If it’s interrupted, some objects stay under the old name.")
        case .copy, .move, .download:
            return String(localized: "This is a large operation.")
        }
    }

    /// `≈ N (copy, delete, list)` — spec 5.7.
    var estimatedRequests: (count: Int, breakdown: String) {
        let objects = counter.objects
        let list = max(1, objects / 1000)
        let multipartExtra = counter.largeObjects * 1000
        switch kind {
        case .delete:
            return (list + max(1, objects / 1000), String(localized: "delete, list"))
        case .renameFolder, .move:
            return (list + objects + multipartExtra + max(1, objects / 1000), String(localized: "copy, delete, list"))
        case .copy:
            return (list + objects + multipartExtra, String(localized: "copy, list"))
        case .download:
            return (list + objects, String(localized: "download, list"))
        }
    }
}
