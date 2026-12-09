import AppKit
import BucketeerCore
@testable import BucketeerTransfer
import Foundation
import Testing
@testable import BucketeerApp

@Suite("Transfer UI logic")
@MainActor
struct TransferUITests {
    let account = UUID()

    private func object(_ key: String, bucket: String = "b", account: UUID? = nil) -> DraggedObject {
        DraggedObject(accountID: account ?? self.account, bucket: bucket, key: key, isFolder: key.hasSuffix("/"))
    }

    @Test func dropRulesFollowSpec12() {
        let target = Location(accountID: account, bucket: "b", prefix: "dest/")
        let all: NSDragOperation = [.copy, .move, .generic]
        // Finder files → upload.
        #expect(DropRules.action(objects: [], hasFiles: true, target: target, mask: .copy) == .upload)
        #expect(DropRules.action(objects: [], hasFiles: false, target: target, mask: all) == .reject)
        // Same bucket: move; ⌥ forces copy.
        #expect(DropRules.action(objects: [object("a.txt")], hasFiles: false, target: target, mask: all) == .move)
        #expect(DropRules.action(objects: [object("a.txt")], hasFiles: false, target: target, mask: .copy) == .copy)
        // Other bucket: copy; ⌘ forces move.
        #expect(DropRules.action(objects: [object("a.txt", bucket: "other")], hasFiles: false, target: target, mask: all) == .copy)
        #expect(DropRules.action(objects: [object("a.txt", bucket: "other")], hasFiles: false, target: target, mask: .generic) == .move)
        // Into itself / no-op moves / other accounts are rejected.
        #expect(DropRules.action(objects: [object("dest/")], hasFiles: false, target: target, mask: all) == .reject)
        #expect(DropRules.action(objects: [object("dest/x.txt")], hasFiles: false, target: target, mask: all) == .reject)
        #expect(DropRules.action(objects: [object("dest/x.txt")], hasFiles: false, target: target, mask: .copy) == .copy)
        #expect(DropRules.action(objects: [object("a.txt", account: UUID())], hasFiles: false, target: target, mask: all) == .reject)
    }

    @Test func draggedObjectsRoundTripThroughPasteboard() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("BucketeerTest-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        let items = [object("a/b.txt"), object("dir/")].map { value -> NSPasteboardItem in
            let item = NSPasteboardItem()
            item.setData(try! JSONEncoder().encode(value), forType: DraggedObject.pasteboardType)
            return item
        }
        pasteboard.writeObjects(items)
        #expect(DraggedObject.read(pasteboard) == [object("a/b.txt"), object("dir/")])
        #expect(FinderPasteboard.fileURLs(pasteboard) == nil)
    }

    @Test func promiseProviderCarriesObjectAndURI() {
        let provider = ObjectPromiseProvider(fileType: "public.data", delegate: ObjectPromiseDelegate.shared)
        provider.object = object("logs/2026/app.log")
        provider.fileName = "app.log"
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("BucketeerTest-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let types = provider.writableTypes(for: pasteboard)
        #expect(types.contains(DraggedObject.pasteboardType))
        #expect(types.contains(.string))
        #expect(provider.pasteboardPropertyList(forType: .string) as? String == "s3://b/logs/2026/app.log")
        #expect(ObjectPromiseDelegate.shared.filePromiseProvider(provider, fileNameForType: "public.data") == "app.log")
    }

    @Test func settingsMapToEngineConfiguration() throws {
        let defaults = try #require(UserDefaults(suiteName: "BucketeerAppTests-\(UUID().uuidString)"))
        defaults.register(defaults: SettingsKey.defaults)
        var config = TransferSettingsMapping.configuration(defaults)
        #expect(config.maxConcurrentFiles == 4 && config.maxConcurrentParts == 4)
        #expect(config.multipartThreshold == 16 * 1024 * 1024)
        #expect(config.partSize == nil)
        #expect(config.uploadSpeedLimit == nil && config.downloadSpeedLimit == nil)
        #expect(config.conflictPolicy == .ask)
        #expect(config.largeOperationThreshold == LargeOperationThreshold(objects: 10_000, bytes: 100_000_000_000))
        #expect(config.historyRetention == TimeInterval(24 * 60 * 60))
        defaults.set(40, forKey: SettingsKey.simultaneousTransfers)
        defaults.set(32, forKey: SettingsKey.partSizeMB)
        defaults.set(true, forKey: SettingsKey.limitUpload)
        defaults.set(5, forKey: SettingsKey.uploadLimitMBps)
        defaults.set("keepBoth", forKey: SettingsKey.conflictPolicy)
        defaults.set(500, forKey: SettingsKey.largeOperationObjects)
        defaults.set("manual", forKey: SettingsKey.removeFinished)
        defaults.set(0, forKey: SettingsKey.retryCount)
        config = TransferSettingsMapping.configuration(defaults)
        #expect(config.maxConcurrentFiles == 16)
        #expect(config.partSize == Int64(32 * 1024 * 1024))
        #expect(config.uploadSpeedLimit == 5_000_000)
        #expect(config.conflictPolicy == .keepBoth)
        #expect(config.largeOperationThreshold == LargeOperationThreshold(objects: 500, bytes: 100_000_000_000))
        #expect(config.historyRetention == nil)
        #expect(config.maxRetries == 0)
    }

    private func job(_ state: TransferJobState, kind: TransferJobKind = .upload, total: Int64 = 2_000_000, done: Int64 = 1_000_000,
                     items: Int = 1, completed: Int = 0, failed: Int = 0, spec: TransferJobSpec? = nil) -> TransferJobSnapshot {
        let spec = spec ?? .upload(UploadSpec(sources: [LocalLocation(path: "/tmp/file.bin")], bucket: "b", prefix: "web/",
                                              options: BucketeerTransfer.UploadOptions()))
        return TransferJobSnapshot(id: UUID(), kind: kind, accountID: account.uuidString, title: "", spec: spec, state: state,
                                   pauseReason: nil, createdAt: Date(), finishedAt: Date(), totalBytes: total, transferredBytes: done,
                                   totalItems: items, completedItems: completed, skippedItems: 0, failedItems: failed,
                                   itemsNeedingAccess: 0, itemsWithChangedLocalFile: 0, speed: 0, estimatedTimeRemaining: nil,
                                   error: nil, underlyingError: nil, isAwaitingDecision: false, preparedItems: 0, note: nil)
    }

    @Test func statusLines() {
        #expect(TransferPresentation.status(job(.queued)).text == "Waiting")
        #expect(TransferPresentation.status(job(.interrupted)).text.hasPrefix("Interrupted — "))
        #expect(TransferPresentation.status(job(.interrupted, items: 1204, completed: 377)).text == "Interrupted — 377 of \(Format.count(1204)) uploaded")
        let partial = TransferPresentation.status(job(.completed, items: 10, completed: 8, failed: 2))
        #expect(partial.text == "Completed with 2 errors" && partial.tone == .warning)
        let rename = CopySpec(sourceBucket: "b", destinationBucket: "b",
                              entries: [CopyEntry(source: .prefix("logs-2025/"), destination: "archive-2025/")], isMove: true)
        #expect(TransferPresentation.isRename(rename))
        #expect(TransferPresentation.name(job(.completed, kind: .move, spec: .copy(rename))) == "logs-2025 — 1 item")
        // Finished renames say where to (review N3-1).
        #expect(TransferPresentation.completedLine(job(.completed, kind: .move, spec: .copy(rename))) == "Renamed to “archive-2025”")
        let deleted = job(.cancelled, kind: .delete, items: 12_400, completed: 4_000,
                          spec: .delete(DeleteSpec(bucket: "b", entries: [.prefix("x/")], allVersions: false)))
        #expect(TransferPresentation.status(deleted).text == "Stopped. \(Format.count(4000)) of \(Format.count(12_400)) objects were already deleted.")
    }

    @Test func largeOperationTexts() {
        let rename = CopySpec(sourceBucket: "b", destinationBucket: "b",
                              entries: [CopyEntry(source: .prefix("logs-2025/"), destination: "archive-2025/")], isMove: true)
        let text = TransferPresentation.largeOperation(kind: .move, spec: .copy(rename), versioned: nil)
        #expect(text.title == "Rename folder “logs-2025” to “archive-2025”?")
        #expect(text.verb == "Rename" && !text.isIrreversible)
        // No team jargon; says what an interruption leaves behind (review N2-5).
        #expect(!text.explanation.contains("atomic") && text.explanation.hasSuffix("some objects stay under the old name."))
        let delete = TransferPresentation.largeOperation(kind: .delete, spec: .delete(DeleteSpec(bucket: "b", entries: [.prefix("x/")], allVersions: false)),
                                                         versioned: false)
        #expect(delete.isIrreversible && delete.explanation.contains("can’t be recovered"))
        let estimate = LargeOperationEstimate(objects: 184_220, listRequests: 185, copyRequests: 184_220, deleteRequests: 185, isComplete: true)
        #expect(TransferPresentation.requests(estimate, kind: .move) == "≈ \(Format.count(184_600)) (copy, delete, list)")
        #expect(TransferPresentation.rounded(368_765) == 368_800)
        #expect(TransferPresentation.rounded(950) == 950)
    }

    @Test func conflictTexts() {
        let remote = TransferConflict(jobID: UUID(), jobKind: .upload, name: "x.txt", container: "bucket/folder/", isRemote: true, pendingConflicts: 0)
        #expect(TransferPromptCenter.conflictText(remote, versioned: true).title == "An item named “x.txt” already exists in “folder”.")
        #expect(TransferPromptCenter.conflictText(remote, versioned: true).message == "The current version will be kept as a previous version.")
        #expect(TransferPromptCenter.conflictText(remote, versioned: false).message.contains("can’t be recovered"))
        let root = TransferConflict(jobID: UUID(), jobKind: .copy, name: "x.txt", container: "bucket/", isRemote: true, pendingConflicts: 0)
        #expect(TransferPromptCenter.conflictText(root, versioned: nil).title.hasSuffix("in “bucket”."))
    }

    @Test func s3URIBreaksAtPathJoints() {
        // Zero-width spaces only after / - . _ (review N3-8); the copied value is unchanged.
        let shown = CopyableValue.breakable("s3://ui-demo/README.md")
        #expect(shown.replacingOccurrences(of: "\u{200B}", with: "") == "s3://ui-demo/README.md")
        #expect(shown == "s3:/\u{200B}/\u{200B}ui-\u{200B}demo/\u{200B}README.\u{200B}md")
    }

    @Test func uploadOptionsMapToEngine() {
        var options = UploadOptions(storageClass: "STANDARD_IA", encryption: .sseKMS, kmsKeyID: "alias/prod", useBucketKey: true)
        #expect(options.engineOptions == BucketeerTransfer.UploadOptions(storageClass: "STANDARD_IA", encryption: .kms(keyID: "alias/prod", bucketKey: true)))
        #expect(UploadOptions(options.engineOptions) == options)
        options = UploadOptions()
        #expect(options.engineOptions == BucketeerTransfer.UploadOptions())
    }
}

@Suite("Local network host detection")
struct LocalNetworkHostTests {
    @Test func classifiesHosts() {
        #expect(LocalNetworkHost.isLocal("192.168.0.6:9000"))
        #expect(LocalNetworkHost.isLocal("10.1.2.3"))
        #expect(LocalNetworkHost.isLocal("172.20.0.1:443"))
        #expect(LocalNetworkHost.isLocal("nas.local:9000"))
        #expect(LocalNetworkHost.isLocal("[fe80::1]:9000"))
        #expect(!LocalNetworkHost.isLocal("127.0.0.1:19000"))
        #expect(!LocalNetworkHost.isLocal("172.32.0.1"))
        #expect(!LocalNetworkHost.isLocal("s3.eu-central-1.amazonaws.com"))
    }
}
