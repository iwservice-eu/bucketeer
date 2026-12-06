import BucketeerCore
import CryptoKit
import Foundation
import UniformTypeIdentifiers

// Executing items: upload (single PUT / multipart), download (Range into .part), server-side copy, delete.

extension TransferEngine {
    // MARK: - Item dispatch

    static func processItem(_ context: JobContext, itemID: UUID) async {
        guard let item = await context.engine.beginItem(context.jobID, itemID: itemID) else { return }
        do {
            let state: TransferItemState
            switch context.spec {
            case .upload(let spec): state = try await upload(context, spec: spec, item: item)
            case .download(let spec): state = try await download(context, spec: spec, item: item)
            case .copy(let spec): state = try await copy(context, spec: spec, item: item)
            case .delete: return
            }
            await context.engine.finishItem(context.jobID, itemID: itemID, state: state)
        } catch {
            await handleItemError(context, itemID: itemID, error: error)
        }
    }

    private static func handleItemError(_ context: JobContext, itemID: UUID, error: any Error) async {
        let engine = context.engine
        let id = context.jobID
        switch ErrorClassifier.classify(error, provider: nil) {
        case .cancelled:
            if case TransferError.stopped = error {
                await engine.finishItem(id, itemID: itemID, state: .cancelled)
                await engine.cancel(id)
            } else if Task.isCancelled {
                await engine.finishItem(id, itemID: itemID, state: .queued)
            } else {
                await engine.finishItem(id, itemID: itemID, state: .failed, error: error)
            }
        case .signIn:
            await engine.finishItem(id, itemID: itemID, state: .queued)
            await engine.signInRequired(accountID: context.accountID, error: error)
        case .needsAccess:
            if case .download = context.spec {
                await engine.finishItem(id, itemID: itemID, state: .queued)
                await engine.jobNeedsAccess(id, error: error)
            } else {
                await engine.finishItem(id, itemID: itemID, state: .needsAccess, error: error)
            }
        case .localFileChanged:
            await engine.finishItem(id, itemID: itemID, state: .localFileChanged, error: error)
        case .transient, .permanent:
            await engine.finishItem(id, itemID: itemID, state: .failed, error: error)
            if case .upload(let spec) = context.spec, spec.options.encryption != nil || spec.options.storageClass != nil,
               ErrorClassifier.isOptionsRejection(error) {
                await engine.pauseForRejectedOptions(id, error: error)
            }
        }
    }

    // MARK: - Conflicts

    static func objectExists(_ context: JobContext, bucket: String, key: String) async throws -> Bool {
        do {
            _ = try await context.retry.run { try await context.client.headObject(bucket: bucket, key: key) }
            return true
        } catch let error as S3ServiceError where error.statusCode == 404 {
            return false
        }
    }

    /// Returns the key to write to, or nil to skip. Throws `stopped` for “Stop”.
    static func resolveRemoteConflict(_ context: JobContext, bucket: String, key: String) async throws -> String? {
        if await context.engine.effectiveConflictPolicy(context.jobID) == .replace { return key }
        guard try await objectExists(context, bucket: bucket, key: key) else { return key }
        let parent = RemotePaths.parent(of: key)
        let name = RemotePaths.lastComponent(of: key, keepTrailingSlash: true)
        let resolution = await context.engine.decideConflict(context.jobID, name: RemotePaths.lastComponent(of: key),
                                                             container: "\(bucket)/\(parent)", isRemote: true)
        switch resolution {
        case .replace: return key
        case .skip: return nil
        case .stop: throw TransferError.stopped
        case .keepBoth:
            for n in 2...10_000 {
                let candidate = parent + RemotePaths.numbered(name, n)
                if try await !objectExists(context, bucket: bucket, key: candidate) { return candidate }
            }
            throw TransferError.invalidKey(key)
        }
    }

    // MARK: - Upload

    private static func upload(_ context: JobContext, spec: UploadSpec, item: TransferItem) async throws -> TransferItemState {
        guard let rootIndex = item.sourceRootIndex, spec.sources.indices.contains(rootIndex), var key = item.destinationKey else {
            throw TransferError.localFileMissing(item.displayName)
        }
        let rootURL = try await context.engine.grant(context.jobID, location: spec.sources[rootIndex], purpose: .readSource)
        let fileURL = item.localRelativePath.map { rootURL.appendingPathComponent($0) } ?? rootURL
        let (size, modified) = try localAttributes(fileURL)
        if let recordedSize = item.localFileSize {
            if recordedSize != size || !sameDate(item.localModificationDate, modified) { throw TransferError.localFileChanged }
        } else {
            await context.engine.updateItem(context.jobID, itemID: item.id) {
                $0.localFileSize = size
                $0.localModificationDate = modified
                $0.totalBytes = size
            }
        }
        if !item.conflictResolved {
            guard let resolved = try await resolveRemoteConflict(context, bucket: spec.bucket, key: key) else {
                await context.engine.updateItem(context.jobID, itemID: item.id) { $0.conflictResolved = true }
                return .skipped
            }
            key = resolved
            await context.engine.updateItem(context.jobID, itemID: item.id) {
                $0.conflictResolved = true
                $0.destinationKey = resolved
            }
        }
        let contentType = spec.options.contentType
            ?? (context.config.guessContentType ? guessContentType(fileURL) : nil)
            ?? "application/octet-stream"
        if size < context.config.multipartThreshold && item.multipart == nil {
            try await putSingle(context, spec: spec, itemID: item.id, fileURL: fileURL, key: key, contentType: contentType)
        } else {
            try await putMultipart(context, spec: spec, item: item, fileURL: fileURL, key: key, size: size,
                                   modified: modified, contentType: contentType)
        }
        return .completed
    }

    static func uploadHeaders(_ options: UploadOptions, contentType: String?) -> [String: String] {
        var headers: [String: String] = [:]
        if let contentType { headers["Content-Type"] = contentType }
        if let storageClass = options.storageClass, !storageClass.isEmpty { headers["x-amz-storage-class"] = storageClass }
        switch options.encryption {
        case .s3:
            headers["x-amz-server-side-encryption"] = "AES256"
        case .kms(let keyID, let bucketKey):
            headers["x-amz-server-side-encryption"] = "aws:kms"
            if let keyID, !keyID.isEmpty { headers["x-amz-server-side-encryption-aws-kms-key-id"] = keyID }
            if bucketKey { headers["x-amz-server-side-encryption-bucket-key-enabled"] = "true" }
        case nil:
            break
        }
        for (name, value) in options.userMetadata { headers["x-amz-meta-\(name.lowercased())"] = value }
        return headers
    }

    private static func putSingle(_ context: JobContext, spec: UploadSpec, itemID: UUID, fileURL: URL, key: String,
                                  contentType: String) async throws {
        let signBody = !context.client.allowsUnsignedPayload
        let hashes = try FileHashing.hash(fileURL, range: nil, sha256: signBody, copyTo: nil)
        var headerValues = uploadHeaders(spec.options, contentType: contentType)
        headerValues["Content-MD5"] = hashes.md5Base64
        let headers = headerValues
        let payloadHash = signBody ? hashes.sha256Hex! : SigV4.unsignedPayload
        let slot = itemID.uuidString
        let board = context.board, jobID = context.jobID
        let size = Int64((try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0)
        defer { board.clear(job: jobID, slot: slot) }
        try await context.retry.run {
            let response = try await sendUpload(context, operation: "PutObject", bucket: spec.bucket, key: key, query: [],
                                                headers: headers, payloadHash: payloadHash, fileURL: fileURL, slot: slot,
                                                capacity: size)
            try verifyETag(response.value(forHTTPHeaderField: "ETag"), md5Hex: hashes.md5Hex,
                           encryption: spec.options.encryption, context: context)
        }
        // Acknowledged: the provisional bytes become committed ones in one step (no dip, no double count).
        await context.engine.updateItem(jobID, itemID: itemID) {
            $0.transferredBytes = size
            board.clear(job: jobID, slot: slot)
        }
    }

    private static func putMultipart(_ context: JobContext, spec: UploadSpec, item: TransferItem, fileURL: URL, key: String,
                                     size: Int64, modified: Date, contentType: String) async throws {
        let engine = context.engine
        var options = PutOptions(contentType: contentType, storageClass: spec.options.storageClass,
                                 encryption: spec.options.encryption?.serverSideEncryption, userMetadata: spec.options.userMetadata)
        if options.storageClass?.isEmpty == true { options.storageClass = nil }
        let multipart = try await prepareMultipart(context, bucket: spec.bucket, key: key, item: item, size: size,
                                                   preferredPartSize: context.config.partSize, options: options)
        let done = Set(multipart.parts.map(\.number))
        let count = PartSizing.partCount(for: size, partSize: multipart.partSize)
        let remaining = (1...count).filter { !done.contains($0) }
        let signBody = !context.client.allowsUnsignedPayload
        let temporary = context.config.effectiveTemporaryDirectory
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)

        try await forEachConcurrently(remaining, width: context.config.maxConcurrentParts) { part in
            let range = PartSizing.range(part: part, partSize: multipart.partSize, totalSize: size)
            let chunk = temporary.appendingPathComponent("\(UUID().uuidString).chunk")
            defer { try? FileManager.default.removeItem(at: chunk) }
            let hashes = try FileHashing.hash(fileURL, range: range, sha256: signBody, copyTo: chunk)
            let headers = ["Content-MD5": hashes.md5Base64]
            let payloadHash = signBody ? hashes.sha256Hex! : SigV4.unsignedPayload
            let slot = "\(item.id.uuidString)#\(part)"
            defer { context.board.clear(job: context.jobID, slot: slot) }
            let eTag: String = try await context.retry.run {
                let response = try await sendUpload(
                    context, operation: "UploadPart", bucket: spec.bucket, key: key,
                    query: S3Client.partQuery(uploadID: multipart.uploadID, partNumber: part),
                    headers: headers, payloadHash: payloadHash, fileURL: chunk, slot: slot, capacity: Int64(range.count))
                let eTag = response.value(forHTTPHeaderField: "ETag")
                try verifyETag(eTag, md5Hex: hashes.md5Hex, encryption: spec.options.encryption, context: context)
                guard let trimmed = trimETag(eTag) else { throw TransferError.missingETag }
                return trimmed
            }
            let record = TransferPartRecord(number: part, eTag: eTag, size: Int64(range.count))
            let board = context.board, jobID = context.jobID
            // The part is acknowledged: swap its provisional bytes for the committed size in one actor step.
            await engine.updateItem(jobID, itemID: item.id) {
                $0.multipart?.parts.append(record)
                $0.transferredBytes = min($0.totalBytes, $0.transferredBytes + record.size)
                board.clear(job: jobID, slot: slot)
            }
        }

        // The file must not have changed while its parts were read.
        let (sizeAfter, modifiedAfter) = try localAttributes(fileURL)
        guard sizeAfter == size, sameDate(modifiedAfter, modified) else { throw TransferError.localFileChanged }
        try await completeMultipart(context, bucket: spec.bucket, key: key, itemID: item.id, uploadID: multipart.uploadID,
                                    partCount: count, size: size)
    }

    /// Resumes a known upload (verifying parts with ListParts, by exact key + upload ID) or starts a new one.
    private static func prepareMultipart(_ context: JobContext, bucket: String, key: String, item: TransferItem, size: Int64,
                                         preferredPartSize: Int64?, options: PutOptions) async throws -> MultipartRecord {
        var note: String?
        if var existing = item.multipart {
            do {
                let uploadID = existing.uploadID
                let serverParts = try await context.retry.run {
                    try await context.client.listAllParts(bucket: bucket, key: key, uploadID: uploadID)
                }
                let journal = Dictionary(existing.parts.map { ($0.number, $0.eTag) }, uniquingKeysWith: { $1 })
                existing.parts = serverParts.compactMap { part in
                    let range = PartSizing.range(part: part.partNumber, partSize: existing.partSize, totalSize: size)
                    guard part.size == Int64(range.count) else { return nil }
                    if let recorded = journal[part.partNumber], trimETag(recorded) != trimETag(part.eTag) { return nil }
                    return TransferPartRecord(number: part.partNumber, eTag: part.eTag, size: part.size)
                }
                let resumed = existing
                await context.engine.updateItem(context.jobID, itemID: item.id, persistNow: true) {
                    $0.multipart = resumed
                    $0.transferredBytes = resumed.parts.reduce(0) { $0 + $1.size }
                }
                return resumed
            } catch let error as S3ServiceError where error.code == "NoSuchUpload" || error.statusCode == 404 {
                note = "Restarted — the unfinished upload was removed on the server"
            }
        }
        let partSize = try PartSizing.partSize(for: size, preferred: preferredPartSize)
        let uploadID = try await context.retry.run {
            try await context.client.createMultipartUpload(bucket: bucket, key: key, options: options)
        }
        let record = MultipartRecord(uploadID: uploadID, partSize: partSize, parts: [])
        let restartNote = note
        await context.engine.updateItem(context.jobID, itemID: item.id, persistNow: true) {
            $0.multipart = record
            $0.transferredBytes = 0
            if let restartNote { $0.note = restartNote }
        }
        return record
    }

    private static func completeMultipart(_ context: JobContext, bucket: String, key: String, itemID: UUID, uploadID: String,
                                          partCount: Int, size: Int64) async throws {
        guard let parts = await context.engine.itemSnapshot(context.jobID, itemID: itemID)?.multipart?.parts else {
            throw TransferError.missingETag
        }
        let unique = Dictionary(parts.map { ($0.number, $0) }, uniquingKeysWith: { $1 })
        guard unique.count == partCount else {
            throw S3ClientError.invalidResponse("Only \(unique.count) of \(partCount) parts were uploaded")
        }
        let completed = unique.values.sorted { $0.number < $1.number }.map { CompletedPart(partNumber: $0.number, eTag: $0.eTag) }
        do {
            try await context.retry.run {
                _ = try await context.client.completeMultipartUpload(bucket: bucket, key: key, uploadID: uploadID, parts: completed)
            }
        } catch let error as S3ServiceError where error.code == "NoSuchUpload" {
            // A retried Complete after a lost response: accept when the object is there with the right size.
            let head = try await context.client.headObject(bucket: bucket, key: key)
            guard head.size == size else { throw error }
        }
        await context.engine.updateItem(context.jobID, itemID: itemID, persistNow: true) { $0.multipart = nil }
    }

    /// Streams a PUT from a file, following one region redirect. Progress goes to the in-flight board.
    private static func sendUpload(_ context: JobContext, operation: String, bucket: String, key: String,
                                   query: [URLQueryItem], headers: [String: String], payloadHash: String,
                                   fileURL: URL, slot: String, capacity: Int64) async throws -> HTTPURLResponse {
        let board = context.board
        let jobID = context.jobID
        var redirected = false
        while true {
            let request = try await context.client.signedRequest(method: "PUT", bucket: bucket, key: key, query: query,
                                                                 headers: headers, payloadHash: payloadHash)
            board.begin(job: jobID, slot: slot, capacity: capacity)
            do {
                let (body, response) = try await context.session.upload(request, fromFile: fileURL, limiter: context.uploadLimiter) {
                    board.add(job: jobID, slot: slot, $0)
                }
                // Success keeps the provisional bytes until the caller commits the acknowledged size.
                if (200..<300).contains(response.statusCode) { return response }
                board.clear(job: jobID, slot: slot)
                if !redirected, await context.client.learnRegion(from: response, body: body, bucket: bucket) {
                    redirected = true
                    continue
                }
                throw S3ServiceError.fromResponse(operation: operation, response: response, body: body)
            } catch {
                board.clear(job: jobID, slot: slot)
                throw error
            }
        }
    }

    /// Small signed request through the transfer session (CopyObject with explicit headers).
    static func sendData(_ context: JobContext, operation: String, method: String, bucket: String, key: String,
                         query: [URLQueryItem] = [], headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
        var redirected = false
        while true {
            let request = try await context.client.signedRequest(method: method, bucket: bucket, key: key, query: query,
                                                                 headers: headers, payloadHash: SigV4.emptyPayloadHash)
            let (body, response) = try await context.session.data(request)
            if (200..<300).contains(response.statusCode) {
                if let error = S3ServiceError.errorDocument(in: body, operation: operation) { throw error }
                return (body, response)
            }
            if !redirected, await context.client.learnRegion(from: response, body: body, bucket: bucket) {
                redirected = true
                continue
            }
            throw S3ServiceError.fromResponse(operation: operation, response: response, body: body)
        }
    }

    // MARK: - Download

    private static func download(_ context: JobContext, spec: DownloadSpec, item: TransferItem) async throws -> TransferItemState {
        guard let key = item.sourceKey, let relative = item.localRelativePath else { throw TransferError.invalidKey(item.displayName) }
        let rootURL = try await context.engine.grant(context.jobID, location: spec.destination, purpose: .writeDestination)
        var components = RemotePaths.safeLocalComponents(relative)
        guard !components.isEmpty else { throw TransferError.invalidKey(key) }
        let fm = FileManager.default
        if item.isFolderMarker {
            try mapFileErrors(rootURL.path) {
                try fm.createDirectory(at: localURL(rootURL, components), withIntermediateDirectories: true)
            }
            return .completed
        }
        var finalURL = localURL(rootURL, components)
        var partialRelative = item.partialRelativePath
        if !item.conflictResolved {
            if fm.fileExists(atPath: finalURL.path) {
                let resolution: ConflictResolution = spec.isCache ? .replace : await context.engine.decideConflict(
                    context.jobID, name: finalURL.lastPathComponent, container: finalURL.deletingLastPathComponent().path, isRemote: false)
                switch resolution {
                case .replace: break
                case .skip:
                    await context.engine.updateItem(context.jobID, itemID: item.id) { $0.conflictResolved = true }
                    return .skipped
                case .stop: throw TransferError.stopped
                case .keepBoth:
                    let name = components[components.count - 1]
                    for n in 2...10_000 {
                        components[components.count - 1] = RemotePaths.numbered(name, n)
                        finalURL = localURL(rootURL, components)
                        if !fm.fileExists(atPath: finalURL.path) { break }
                    }
                }
            }
            var partial = components
            partial[partial.count - 1] += ".part"
            let newRelative = components.joined(separator: "/")
            let newPartial = partial.joined(separator: "/")
            partialRelative = newPartial
            await context.engine.updateItem(context.jobID, itemID: item.id, persistNow: true) {
                $0.conflictResolved = true
                $0.localRelativePath = newRelative
                $0.partialRelativePath = newPartial
            }
        }
        let partialURL = localURL(rootURL, RemotePaths.safeLocalComponents(partialRelative ?? relative + ".part"))
        try mapFileErrors(rootURL.path) {
            try fm.createDirectory(at: partialURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try await context.retry.run {
            try await downloadAttempt(context, bucket: spec.bucket, key: key, itemID: item.id, partialURL: partialURL)
        }
        try mapFileErrors(rootURL.path) {
            if fm.fileExists(atPath: finalURL.path) { try fm.removeItem(at: finalURL) }
            try fm.moveItem(at: partialURL, to: finalURL)
        }
        return .completed
    }

    private static func downloadAttempt(_ context: JobContext, bucket: String, key: String, itemID: UUID, partialURL: URL) async throws {
        let engine = context.engine
        let jobID = context.jobID
        let board = context.board
        let slot = itemID.uuidString
        defer { board.clear(job: jobID, slot: slot) }
        for _ in 0..<2 {
            guard let current = await engine.itemSnapshot(jobID, itemID: itemID) else { throw CancellationError() }
            var offset: Int64 = 0
            if current.eTag != nil, let existing = fileSize(partialURL) {
                offset = existing
                // Already complete: re-fetch the last byte to get fresh headers (and verify nothing changed).
                if current.totalBytes > 0 && offset >= current.totalBytes { offset = current.totalBytes - 1 }
            } else {
                try? FileManager.default.removeItem(at: partialURL)
            }
            var headers: [String: String] = [:]
            if offset > 0 {
                headers["Range"] = "bytes=\(offset)-"
                if let eTag = current.eTag { headers["If-Match"] = "\"\(eTag)\"" }
            }
            let query = current.sourceVersionID.map { [URLQueryItem(name: "versionId", value: $0)] } ?? []
            let startOffset = offset
            await engine.updateItem(jobID, itemID: itemID) { $0.transferredBytes = startOffset }

            var redirected = false
            var outcome: DownloadResponse
            while true {
                let request = try await context.client.signedRequest(method: "GET", bucket: bucket, key: key, query: query, headers: headers)
                board.clear(job: jobID, slot: slot)
                outcome = try await context.session.download(request, to: partialURL, offset: offset, limiter: context.downloadLimiter) {
                    board.add(job: jobID, slot: slot, $0)
                }
                let status = outcome.response.statusCode
                if (200..<300).contains(status) || status == 412 { break }
                if !redirected, await context.client.learnRegion(from: outcome.response, body: outcome.errorBody, bucket: bucket) {
                    redirected = true
                    continue
                }
                throw S3ServiceError.fromResponse(operation: "GetObject", response: outcome.response, body: outcome.errorBody)
            }
            if outcome.response.statusCode == 412 {
                // The object changed since the partial download started: start over.
                try? FileManager.default.removeItem(at: partialURL)
                await engine.updateItem(jobID, itemID: itemID) {
                    $0.eTag = nil
                    $0.transferredBytes = 0
                    $0.note = "Restarted — the object changed on the server"
                }
                continue
            }
            let response = outcome.response
            let eTag = trimETag(response.value(forHTTPHeaderField: "ETag"))
            let partial = outcome.response.statusCode == 206
            var expected = Int64(response.value(forHTTPHeaderField: "Content-Length") ?? "") ?? -1
            if partial, let range = response.value(forHTTPHeaderField: "Content-Range"),
               let total = range.split(separator: "/").last.flatMap({ Int64($0) }) {
                expected = total
            }
            if expected < 0 { expected = (fileSize(partialURL) ?? 0) }
            let encoded = response.value(forHTTPHeaderField: "Content-Encoding").map { !$0.isEmpty && $0 != "identity" } ?? false
            let sse = response.value(forHTTPHeaderField: "x-amz-server-side-encryption")
            let ssec = response.value(forHTTPHeaderField: "x-amz-server-side-encryption-customer-algorithm") != nil
            let finalSize = expected
            await engine.updateItem(jobID, itemID: itemID) {
                if let eTag { $0.eTag = eTag }
                $0.totalBytes = finalSize
            }
            let written = fileSize(partialURL) ?? 0
            if !encoded && written != expected {
                if written > expected { try? FileManager.default.removeItem(at: partialURL) }
                throw TransferError.sizeMismatch(expected: expected, actual: written)
            }
            if context.config.verifyChecksums, !encoded, !ssec, sse != "aws:kms", let eTag, isPlainMD5(eTag) {
                let md5 = try FileHashing.hash(partialURL, range: nil, sha256: false, copyTo: nil).md5Hex
                if md5 != eTag.lowercased() {
                    try? FileManager.default.removeItem(at: partialURL)
                    throw TransferError.checksumMismatch(expected: eTag, actual: md5)
                }
            }
            await engine.updateItem(jobID, itemID: itemID) { $0.transferredBytes = written }
            return
        }
        throw TransferError.sourceChanged
    }

    // MARK: - Copy / move

    private static func copy(_ context: JobContext, spec: CopySpec, item: TransferItem) async throws -> TransferItemState {
        guard let sourceKey = item.sourceKey, var destination = item.destinationKey else { throw TransferError.invalidKey(item.displayName) }
        if spec.sourceBucket == spec.destinationBucket && sourceKey == destination && item.sourceVersionID == nil {
            return .skipped
        }
        if !item.conflictResolved {
            guard let resolved = try await resolveRemoteConflict(context, bucket: spec.destinationBucket, key: destination) else {
                await context.engine.updateItem(context.jobID, itemID: item.id) { $0.conflictResolved = true }
                return .skipped
            }
            destination = resolved
            await context.engine.updateItem(context.jobID, itemID: item.id) {
                $0.conflictResolved = true
                $0.destinationKey = resolved
            }
        }
        let sameBucket = spec.sourceBucket == spec.destinationBucket
        if item.totalBytes > min(context.config.multipartCopyThreshold, S3Client.maximumPartSize) || item.multipart != nil {
            try await copyMultipart(context, spec: spec, item: item, destination: destination, preserveEncryption: sameBucket)
        } else {
            var headers = ["x-amz-copy-source": copySource(bucket: spec.sourceBucket, key: sourceKey, versionID: item.sourceVersionID)]
            if let eTag = item.eTag { headers["x-amz-copy-source-if-match"] = "\"\(eTag)\"" }
            if let storageClass = item.storageClass, storageClass != "STANDARD" { headers["x-amz-storage-class"] = storageClass }
            if sameBucket {
                // Keep the source's encryption explicitly; otherwise CopyObject applies the bucket default (spec 6.7).
                let head = try await context.retry.run {
                    try await context.client.headObject(bucket: spec.sourceBucket, key: sourceKey, versionID: item.sourceVersionID)
                }
                if let sse = head.serverSideEncryption {
                    headers["x-amz-server-side-encryption"] = sse
                    if sse == "aws:kms", let keyID = head.kmsKeyID { headers["x-amz-server-side-encryption-aws-kms-key-id"] = keyID }
                }
            }
            let copyHeaders = headers
            let target = destination
            try await context.retry.run {
                _ = try await sendData(context, operation: "CopyObject", method: "PUT", bucket: spec.destinationBucket,
                                       key: target, headers: copyHeaders)
            }
        }
        if spec.isMove {
            await context.engine.updateItem(context.jobID, itemID: item.id, persistNow: true) { $0.sourceDeletePending = true }
        }
        return .completed
    }

    private static func copyMultipart(_ context: JobContext, spec: CopySpec, item: TransferItem, destination: String,
                                      preserveEncryption: Bool) async throws {
        guard let sourceKey = item.sourceKey else { return }
        let head = try await context.retry.run {
            try await context.client.headObject(bucket: spec.sourceBucket, key: sourceKey, versionID: item.sourceVersionID)
        }
        var encryption: ServerSideEncryption?
        if preserveEncryption, let sse = head.serverSideEncryption {
            encryption = sse == "aws:kms" ? .kms(keyID: head.kmsKeyID, bucketKey: false) : .s3
        }
        let storageClass = item.storageClass.flatMap { $0 == "STANDARD" ? nil : $0 }
        let options = PutOptions(contentType: head.contentType, storageClass: storageClass, encryption: encryption,
                                 userMetadata: head.userMetadata)
        let size = head.size
        let multipart = try await prepareMultipart(context, bucket: spec.destinationBucket, key: destination, item: item, size: size,
                                                   preferredPartSize: context.config.copyPartSize, options: options)
        let done = Set(multipart.parts.map(\.number))
        let count = PartSizing.partCount(for: size, partSize: multipart.partSize)
        let remaining = (1...count).filter { !done.contains($0) }
        try await forEachConcurrently(remaining, width: context.config.maxConcurrentParts) { part in
            let range = PartSizing.range(part: part, partSize: multipart.partSize, totalSize: size)
            let copied = try await context.retry.run {
                try await context.client.uploadPartCopy(
                    sourceBucket: spec.sourceBucket, sourceKey: sourceKey, sourceVersionID: item.sourceVersionID,
                    range: range.lowerBound...(range.upperBound - 1), bucket: spec.destinationBucket, key: destination,
                    uploadID: multipart.uploadID, partNumber: part)
            }
            let record = TransferPartRecord(number: part, eTag: copied.eTag, size: Int64(range.count))
            await context.engine.updateItem(context.jobID, itemID: item.id) {
                $0.multipart?.parts.append(record)
                $0.transferredBytes += record.size
            }
        }
        try await completeMultipart(context, bucket: spec.destinationBucket, key: destination, itemID: item.id,
                                    uploadID: multipart.uploadID, partCount: count, size: size)
    }

    static func copySource(bucket: String, key: String, versionID: String?) -> String {
        var source = "/\(S3Encoding.encodePathComponent(bucket))/\(S3Encoding.encodeKey(key))"
        if let versionID { source += "?versionId=\(S3Encoding.encodePathComponent(versionID))" }
        return source
    }

    /// Move, second phase: delete the copied sources in batches of 1000.
    static func deleteMovedSources(_ context: JobContext, items: [TransferItem]) async throws {
        guard case .copy(let spec) = context.spec, !items.isEmpty else { return }
        for start in stride(from: 0, to: items.count, by: S3Client.maxKeysPerDeleteRequest) {
            let batch = Array(items[start..<min(start + S3Client.maxKeysPerDeleteRequest, items.count)])
            let objects = batch.compactMap { $0.sourceKey.map { S3ObjectIdentifier(key: $0) } }
            let result = try await context.retry.run {
                try await context.client.deleteObjects(bucket: spec.sourceBucket, objects: objects, quiet: true)
            }
            let failures = Dictionary(result.errors.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            var failed: [UUID: TransferErrorInfo] = [:]
            for item in batch {
                guard let key = item.sourceKey, let error = failures[key] else { continue }
                failed[item.id] = TransferErrorInfo(message: "Copied, but the original couldn’t be deleted: \(error.message)",
                                                    operation: "DeleteObjects", code: error.code)
            }
            await context.engine.finishSourceDeletes(context.jobID, itemIDs: batch.map(\.id), failed: failed)
        }
    }

    // MARK: - Delete

    static func runDeletes(_ context: JobContext, itemIDs: [UUID]) async throws {
        guard case .delete(let spec) = context.spec else { return }
        let slots = context.engine.fileSlots
        let batches = stride(from: 0, to: itemIDs.count, by: S3Client.maxKeysPerDeleteRequest).map {
            Array(itemIDs[$0..<min($0 + S3Client.maxKeysPerDeleteRequest, itemIDs.count)])
        }
        await withTaskGroup(of: Void.self) { group in
            for batch in batches {
                do { try await slots.acquire() } catch { break }
                group.addTask {
                    await deleteBatch(context, bucket: spec.bucket, itemIDs: batch)
                    await slots.release()
                }
            }
        }
        try Task.checkCancellation()
    }

    private static func deleteBatch(_ context: JobContext, bucket: String, itemIDs: [UUID]) async {
        let engine = context.engine
        let items = await engine.beginItems(context.jobID, itemIDs: itemIDs)
        guard !items.isEmpty else { return }
        let objects = items.compactMap { item in item.sourceKey.map { S3ObjectIdentifier(key: $0, versionID: item.sourceVersionID) } }
        do {
            let result = try await context.retry.run {
                try await context.client.deleteObjects(bucket: bucket, objects: objects, quiet: true)
            }
            struct Identity: Hashable { var key: String; var version: String? }
            var errors: [Identity: S3DeleteError] = [:]
            for error in result.errors { errors[Identity(key: error.key, version: error.versionID)] = error }
            var failed: [UUID: TransferErrorInfo] = [:]
            for item in items {
                guard let key = item.sourceKey else { continue }
                if let error = errors[Identity(key: key, version: item.sourceVersionID)] ?? errors[Identity(key: key, version: nil)] {
                    failed[item.id] = TransferErrorInfo(message: error.message.isEmpty ? error.code : error.message,
                                                        operation: "DeleteObjects", code: error.code)
                }
            }
            await engine.finishItems(context.jobID, itemIDs: items.map(\.id), failed: failed)
        } catch {
            switch ErrorClassifier.classify(error, provider: nil) {
            case .cancelled:
                await engine.requeueItems(context.jobID, itemIDs: items.map(\.id))
            case .signIn:
                await engine.requeueItems(context.jobID, itemIDs: items.map(\.id))
                await engine.signInRequired(accountID: context.accountID, error: error)
            default:
                let info = TransferErrorInfo(error)
                await engine.finishItems(context.jobID, itemIDs: items.map(\.id),
                                         failed: Dictionary(uniqueKeysWithValues: items.map { ($0.id, info) }))
            }
        }
    }

    // MARK: - Helpers

    static func forEachConcurrently<T: Sendable>(_ elements: [T], width: Int,
                                                 _ body: @escaping @Sendable (T) async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            var iterator = elements.makeIterator()
            for _ in 0..<max(1, width) {
                guard let next = iterator.next() else { break }
                group.addTask { try await body(next) }
            }
            while try await group.next() != nil {
                if let next = iterator.next() { group.addTask { try await body(next) } }
            }
        }
    }

    static func localAttributes(_ url: URL) throws -> (size: Int64, modified: Date) {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let modified = attributes[.modificationDate] as? Date ?? .distantPast
            return (size, modified)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError) {
            throw TransferError.localFileMissing(url.lastPathComponent)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoPermissionError {
            throw TransferError.noAccess(url.path)
        }
    }

    static func sameDate(_ lhs: Date?, _ rhs: Date) -> Bool {
        guard let lhs else { return false }
        return abs(lhs.timeIntervalSince(rhs)) < 0.001
    }

    static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    static func localURL(_ root: URL, _ components: [String]) -> URL {
        components.reduce(root) { $0.appendingPathComponent($1) }
    }

    /// Maps permission errors on local files to `noAccess` (→ needsAccess).
    static func mapFileErrors<T>(_ path: String, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && [NSFileWriteNoPermissionError, NSFileReadNoPermissionError, NSFileWriteVolumeReadOnlyError].contains(error.code) {
            throw TransferError.noAccess(path)
        }
    }

    static func trimETag(_ value: String?) -> String? {
        value?.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")).nilIfEmpty
    }

    static func isPlainMD5(_ eTag: String) -> Bool {
        eTag.count == 32 && eTag.allSatisfy(\.isHexDigit)
    }

    static func verifyETag(_ raw: String?, md5Hex: String, encryption: UploadEncryption?, context: JobContext) throws {
        guard context.config.verifyChecksums, let eTag = trimETag(raw), isPlainMD5(eTag) else { return }
        if case .kms = encryption { return }
        if eTag.lowercased() != md5Hex { throw TransferError.checksumMismatch(expected: md5Hex, actual: eTag) }
    }

    static func guessContentType(_ url: URL) -> String? {
        let ext = url.pathExtension
        guard !ext.isEmpty else { return nil }
        return UTType(filenameExtension: ext)?.preferredMIMEType
    }
}

// MARK: - Engine bookkeeping used by workers

extension TransferEngine {
    func effectiveConflictPolicy(_ id: UUID) -> ConflictPolicy {
        if let answer = jobs[id]?.record.conflictApplyToAll {
            switch answer {
            case .replace: return .replace
            case .skip: return .skip
            case .keepBoth: return .keepBoth
            case .stop: return .ask
            }
        }
        return jobs[id]?.record.conflictPolicy ?? configuration.conflictPolicy
    }

    func beginItems(_ id: UUID, itemIDs: [UUID]) -> [TransferItem] {
        guard jobs[id]?.record.state == .running, let index = jobs[id]?.runtime.itemIndex else { return [] }
        var started: [TransferItem] = []
        mutate(id) { record in
            for itemID in itemIDs {
                guard let position = index[itemID], record.items[position].state == .queued else { continue }
                record.items[position].state = .running
                started.append(record.items[position])
            }
        }
        return started
    }

    func finishItems(_ id: UUID, itemIDs: [UUID], failed: [UUID: TransferErrorInfo]) async {
        guard let index = jobs[id]?.runtime.itemIndex else { return }
        let cancelled = jobs[id]?.record.state == .cancelled
        mutate(id) { record in
            for itemID in itemIDs {
                guard let position = index[itemID] else { continue }
                if let error = failed[itemID] {
                    if cancelled { continue }
                    record.items[position].state = .failed
                    record.items[position].error = error
                } else {
                    record.items[position].state = .completed
                }
            }
        }
        await persist(id)
    }

    func requeueItems(_ id: UUID, itemIDs: [UUID]) async {
        guard let index = jobs[id]?.runtime.itemIndex, jobs[id]?.record.state != .cancelled else { return }
        mutate(id) { record in
            for itemID in itemIDs {
                if let position = index[itemID], record.items[position].state == .running { record.items[position].state = .queued }
            }
        }
        await persist(id)
    }

    func finishSourceDeletes(_ id: UUID, itemIDs: [UUID], failed: [UUID: TransferErrorInfo]) async {
        guard let index = jobs[id]?.runtime.itemIndex else { return }
        mutate(id) { record in
            for itemID in itemIDs {
                guard let position = index[itemID] else { continue }
                record.items[position].sourceDeletePending = false
                if let error = failed[itemID] {
                    record.items[position].state = .failed
                    record.items[position].error = error
                }
            }
        }
        await persist(id, immediately: true)
    }
}

// MARK: - Hashing

enum FileHashing {
    struct Result {
        var md5: Data
        var sha256Hex: String?
        var md5Hex: String { md5.map { String(format: "%02x", $0) }.joined() }
        var md5Base64: String { md5.base64EncodedString() }
    }

    /// Reads `url` (or `range` of it) once, computing MD5 (and SHA-256 when needed), optionally copying the bytes to `copyTo`.
    static func hash(_ url: URL, range: Range<Int64>?, sha256: Bool, copyTo: URL?) throws -> Result {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var output: FileHandle?
        if let copyTo {
            FileManager.default.createFile(atPath: copyTo.path, contents: nil)
            output = try FileHandle(forWritingTo: copyTo)
        }
        defer { try? output?.close() }
        var md5 = Insecure.MD5()
        var sha = SHA256()
        var remaining = Int64.max
        if let range {
            try input.seek(toOffset: UInt64(range.lowerBound))
            remaining = Int64(range.count)
        }
        let chunk = 1 << 20
        while remaining > 0 {
            let size = Int(min(Int64(chunk), remaining))
            guard let data = try input.read(upToCount: size), !data.isEmpty else { break }
            md5.update(data: data)
            if sha256 { sha.update(data: data) }
            try output?.write(contentsOf: data)
            remaining -= Int64(data.count)
        }
        let shaHex = sha256 ? sha.finalize().map { String(format: "%02x", $0) }.joined() : nil
        return Result(md5: Data(md5.finalize()), sha256Hex: shaHex)
    }
}
