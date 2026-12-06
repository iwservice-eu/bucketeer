import BucketeerCore
import Foundation

// Expanding a job into items (listing prefixes, enumerating folders) and the large-operation estimate (spec 5.7).

/// Tracks the running estimate while a job is expanded and asks for confirmation once it crosses the threshold.
final class LargeOperationGate {
    private final class Answer: @unchecked Sendable {
        let lock = NSLock()
        var value: Bool?
    }

    private let context: JobContext
    private let title: String
    private let threshold: LargeOperationThreshold?
    private var alreadyConfirmed: Bool
    private(set) var estimate = LargeOperationEstimate()
    private var decision: Task<Bool, Never>?
    private var continuation: AsyncStream<LargeOperationEstimate>.Continuation?
    private let answer = Answer()
    private var lastYield = 0

    init(context: JobContext, title: String, alreadyConfirmed: Bool) {
        self.context = context
        self.title = title
        self.alreadyConfirmed = alreadyConfirmed
        threshold = context.config.largeOperationThreshold
    }

    func listedPage() { estimate.listRequests += 1 }

    /// Adds one object to the estimate (requests per spec 5.7).
    func add(size: Int64) throws {
        estimate.objects += 1
        estimate.totalBytes += size
        let config = context.config
        switch context.kind {
        case .upload:
            if size >= config.multipartThreshold, let part = try? PartSizing.partSize(for: size, preferred: config.partSize) {
                estimate.transferRequests += PartSizing.partCount(for: size, partSize: part) + 2
            } else {
                estimate.transferRequests += 1
            }
        case .download, .open:
            estimate.transferRequests += 1
        case .copy, .move:
            if size > min(config.multipartCopyThreshold, S3Client.maximumPartSize),
               let part = try? PartSizing.partSize(for: size, preferred: config.copyPartSize) {
                estimate.copyRequests += PartSizing.partCount(for: size, partSize: part) + 2
            } else {
                estimate.copyRequests += 1
            }
        case .delete:
            break
        }
        if context.kind == .delete || context.kind == .move {
            estimate.deleteRequests = (estimate.objects + S3Client.maxKeysPerDeleteRequest - 1) / S3Client.maxKeysPerDeleteRequest
        }
        try check()
    }

    private func check() throws {
        if answer.lock.withLock({ answer.value }) == false { throw TransferError.stopped }
        guard !alreadyConfirmed, let threshold else { return }
        if decision != nil {
            if estimate.objects - lastYield >= 500 {
                lastYield = estimate.objects
                continuation?.yield(estimate)
            }
            return
        }
        guard threshold.isExceeded(by: estimate) else { return }
        let (stream, continuation) = AsyncStream<LargeOperationEstimate>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.continuation = continuation
        lastYield = estimate.objects
        let prompt = LargeOperationPrompt(jobID: context.jobID, kind: context.kind, title: title, estimate: estimate, updates: stream)
        let confirm = context.callbacks.confirmLargeOperation
        let answer = self.answer
        decision = Task {
            let ok = await confirm(prompt)
            answer.lock.withLock { answer.value = ok }
            return ok
        }
    }

    /// Final estimate; waits for the answer if the prompt was shown. Throws `stopped` when declined.
    func finish() async throws {
        estimate.isComplete = true
        try check()
        continuation?.yield(estimate)
        continuation?.finish()
        if let decision, await decision.value == false { throw TransferError.stopped }
    }
}

extension TransferEngine {
    static func expand(_ context: JobContext, record: TransferJobRecord) async throws -> [TransferItem] {
        let gate = LargeOperationGate(context: context, title: record.title, alreadyConfirmed: record.largeOperationConfirmed)
        var items: [TransferItem] = []
        let report: @Sendable (Int) async -> Void = { count in await context.engine.setPrepared(context.jobID, count: count) }
        switch record.spec {
        case .upload(let spec):
            items = try await expandUpload(context, spec: spec, gate: gate)
        case .download(let spec):
            items = try await expandDownload(context, spec: spec, gate: gate, report: report)
        case .copy(let spec):
            items = try await expandCopy(context, spec: spec, gate: gate, report: report)
        case .delete(let spec):
            items = try await expandDelete(context, spec: spec, gate: gate, report: report)
        }
        await report(items.count)
        try await gate.finish()
        return items
    }

    /// Estimates a remote operation without creating a job (e.g. “Counting items…” in a delete alert).
    public nonisolated func estimate(_ entries: [RemoteEntry], inBucket bucket: String, accountID: String,
                                     kind: TransferJobKind, allVersions: Bool = false) async throws -> LargeOperationEstimate {
        let context = try await makeContext(jobID: UUID(), kind: kind, accountID: accountID,
                                            spec: .delete(DeleteSpec(bucket: bucket, entries: entries, allVersions: allVersions)))
        let client = context.client
        let gate = LargeOperationGate(context: context, title: "", alreadyConfirmed: true)
        for entry in entries {
            if entry.isPrefix {
                if allVersions {
                    try await Self.listVersions(context, bucket: bucket, prefix: entry.key, gate: gate) { versions in
                        for version in versions { try gate.add(size: version.size) }
                    }
                } else {
                    try await Self.listObjects(context, bucket: bucket, prefix: entry.key, gate: gate) { objects in
                        for object in objects { try gate.add(size: object.size) }
                    }
                }
            } else {
                let head = try? await context.retry.run {
                    try await client.headObject(bucket: bucket, key: entry.key, versionID: entry.versionID)
                }
                try gate.add(size: head?.size ?? 0)
            }
        }
        try await gate.finish()
        return gate.estimate
    }

    // MARK: Listing helpers

    static func listObjects(_ context: JobContext, bucket: String, prefix: String, gate: LargeOperationGate?,
                            page handle: ([S3Object]) async throws -> Void) async throws {
        var token: String?
        repeat {
            let current = token
            let page = try await context.retry.run {
                try await context.client.listObjects(bucket: bucket, prefix: prefix, delimiter: nil, continuationToken: current)
            }
            gate?.listedPage()
            try await handle(page.objects)
            token = page.nextContinuationToken
            try Task.checkCancellation()
        } while token != nil
    }

    static func listVersions(_ context: JobContext, bucket: String, prefix: String, gate: LargeOperationGate?,
                             page handle: ([S3ObjectVersion]) async throws -> Void) async throws {
        var keyMarker: String?
        var versionMarker: String?
        repeat {
            let (key, version) = (keyMarker, versionMarker)
            let page = try await context.retry.run {
                try await context.client.listObjectVersions(bucket: bucket, prefix: prefix, delimiter: nil,
                                                            keyMarker: key, versionIDMarker: version)
            }
            gate?.listedPage()
            try await handle(page.entries)
            keyMarker = page.nextKeyMarker
            versionMarker = page.nextVersionIDMarker
            try Task.checkCancellation()
        } while keyMarker != nil
    }

    // MARK: Per kind

    private static func expandUpload(_ context: JobContext, spec: UploadSpec, gate: LargeOperationGate) async throws -> [TransferItem] {
        var items: [TransferItem] = []
        for (index, source) in spec.sources.enumerated() {
            let rootURL = try await context.engine.grant(context.jobID, location: source, purpose: .readSource)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDirectory) else {
                throw TransferError.noAccess(source.path)
            }
            let rootName = rootURL.lastPathComponent
            if !isDirectory.boolValue {
                let size = (try? localAttributes(rootURL).size) ?? 0
                var item = TransferItem(displayName: rootName, totalBytes: size)
                item.sourceRootIndex = index
                item.destinationKey = spec.prefix + rootName
                items.append(item)
                try gate.add(size: size)
                continue
            }
            let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            guard let enumerator = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: keys) else {
                throw TransferError.noAccess(source.path)
            }
            let basePath = rootURL.standardizedFileURL.path
            while let url = enumerator.nextObject() as? URL {
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                      values.isSymbolicLink != true else { continue }
                if context.config.skipDSStore && url.lastPathComponent == ".DS_Store" { continue }
                let path = url.standardizedFileURL.path
                guard path.hasPrefix(basePath + "/") else { continue }
                let relative = String(path.dropFirst(basePath.count + 1))
                let size = Int64(values.fileSize ?? 0)
                var item = TransferItem(displayName: rootName + "/" + relative, totalBytes: size)
                item.sourceRootIndex = index
                item.localRelativePath = relative
                item.destinationKey = spec.prefix + rootName + "/" + relative
                items.append(item)
                try gate.add(size: size)
                if items.count % 500 == 0 {
                    await context.engine.setPrepared(context.jobID, count: items.count)
                    try Task.checkCancellation()
                }
            }
        }
        return items
    }

    private static func expandDownload(_ context: JobContext, spec: DownloadSpec, gate: LargeOperationGate,
                                       report: @Sendable (Int) async -> Void) async throws -> [TransferItem] {
        var items: [TransferItem] = []
        for entry in spec.entries {
            if entry.isPrefix {
                let folder = RemotePaths.lastComponent(of: entry.key).nilIfEmpty ?? spec.bucket
                try await listObjects(context, bucket: spec.bucket, prefix: entry.key, gate: gate) { objects in
                    for object in objects {
                        let relative = folder + "/" + object.key.dropFirst(entry.key.count)
                        var item = TransferItem(displayName: relative, totalBytes: object.size)
                        item.sourceKey = object.key
                        item.localRelativePath = relative
                        item.eTag = object.eTag
                        item.storageClass = object.storageClass
                        item.isFolderMarker = object.key.hasSuffix("/") && object.size == 0
                        items.append(item)
                        try gate.add(size: object.size)
                    }
                    await report(items.count)
                }
            } else {
                let name = RemotePaths.lastComponent(of: entry.key)
                var item = TransferItem(displayName: name, totalBytes: 0)
                item.sourceKey = entry.key
                item.sourceVersionID = entry.versionID
                item.localRelativePath = name
                do {
                    let head = try await context.retry.run {
                        try await context.client.headObject(bucket: spec.bucket, key: entry.key, versionID: entry.versionID)
                    }
                    item.totalBytes = head.size
                    item.eTag = head.eTag
                    item.storageClass = head.storageClass
                } catch {
                    try rethrowIfJobLevel(error, context: context)
                    item.state = .failed
                    item.error = TransferErrorInfo(error)
                }
                items.append(item)
                try gate.add(size: item.totalBytes)
            }
        }
        return items
    }

    private static func expandCopy(_ context: JobContext, spec: CopySpec, gate: LargeOperationGate,
                                   report: @Sendable (Int) async -> Void) async throws -> [TransferItem] {
        var items: [TransferItem] = []
        for entry in spec.entries {
            if entry.source.isPrefix {
                let prefix = entry.source.key
                try await listObjects(context, bucket: spec.sourceBucket, prefix: prefix, gate: gate) { objects in
                    for object in objects {
                        let destination = entry.destination + object.key.dropFirst(prefix.count)
                        var item = TransferItem(displayName: object.key, totalBytes: object.size)
                        item.sourceKey = object.key
                        item.destinationKey = destination
                        item.eTag = object.eTag
                        item.storageClass = object.storageClass
                        item.isFolderMarker = object.key.hasSuffix("/") && object.size == 0
                        items.append(item)
                        try gate.add(size: object.size)
                    }
                    await report(items.count)
                }
            } else {
                var item = TransferItem(displayName: entry.source.key, totalBytes: 0)
                item.sourceKey = entry.source.key
                item.sourceVersionID = entry.source.versionID
                item.destinationKey = entry.destination
                do {
                    let head = try await context.retry.run {
                        try await context.client.headObject(bucket: spec.sourceBucket, key: entry.source.key,
                                                            versionID: entry.source.versionID)
                    }
                    item.totalBytes = head.size
                    item.eTag = head.eTag
                    item.storageClass = head.storageClass
                } catch {
                    try rethrowIfJobLevel(error, context: context)
                    item.state = .failed
                    item.error = TransferErrorInfo(error)
                }
                items.append(item)
                try gate.add(size: item.totalBytes)
            }
        }
        return items
    }

    private static func expandDelete(_ context: JobContext, spec: DeleteSpec, gate: LargeOperationGate,
                                     report: @Sendable (Int) async -> Void) async throws -> [TransferItem] {
        var items: [TransferItem] = []
        func add(key: String, versionID: String?, size: Int64) throws {
            var item = TransferItem(displayName: key, totalBytes: 0)
            item.sourceKey = key
            item.sourceVersionID = versionID
            items.append(item)
            try gate.add(size: size)
        }
        for entry in spec.entries {
            if entry.isPrefix && spec.allVersions {
                try await listVersions(context, bucket: spec.bucket, prefix: entry.key, gate: gate) { versions in
                    for version in versions { try add(key: version.key, versionID: version.versionID, size: version.size) }
                    await report(items.count)
                }
            } else if entry.isPrefix {
                try await listObjects(context, bucket: spec.bucket, prefix: entry.key, gate: gate) { objects in
                    for object in objects { try add(key: object.key, versionID: nil, size: object.size) }
                    await report(items.count)
                }
            } else {
                try add(key: entry.key, versionID: entry.versionID, size: 0)
            }
        }
        return items
    }

    /// Errors that should stop the whole job during expansion rather than fail one item.
    private static func rethrowIfJobLevel(_ error: any Error, context: JobContext) throws {
        switch ErrorClassifier.classify(error, provider: nil) {
        case .cancelled, .signIn: throw error
        default: break
        }
        if ErrorClassifier.isForeign(error) { throw error }
    }
}
