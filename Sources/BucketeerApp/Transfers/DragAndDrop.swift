import AppKit
import BucketeerCore
import BucketeerTransfer
import SwiftUI
import UniformTypeIdentifiers

// Drag & drop (spec 12): Finder → app uploads, app → Finder file promises (downloads through the engine),
// and moves/copies inside the app.

// MARK: - Pasteboard contents

/// One dragged object or folder; every dragged row carries one of these besides its file promise and S3 URI.
struct DraggedObject: Codable, Hashable, Sendable {
    var accountID: UUID
    var bucket: String
    var key: String
    var isFolder: Bool

    static let pasteboardType = NSPasteboard.PasteboardType("eu.bucketeer.object")

    /// All objects of the current drag (one pasteboard item per row).
    static func read(_ pasteboard: NSPasteboard) -> [DraggedObject] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            item.data(forType: pasteboardType).flatMap { try? JSONDecoder().decode(DraggedObject.self, from: $0) }
        }
    }
}

enum FinderPasteboard {
    /// File URLs dragged or copied from Finder (nil when the pasteboard has none, or it's our own drag).
    static func fileURLs(_ pasteboard: NSPasteboard) -> [URL]? {
        guard pasteboard.availableType(from: [.fileURL]) != nil,
              pasteboard.availableType(from: [DraggedObject.pasteboardType]) == nil else { return nil }
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return urls?.isEmpty == false ? urls : nil
    }
}

// MARK: - Operation rules (spec 12.3)

enum DropRules {
    enum Action: Equatable {
        case upload
        case copy
        case move
        case reject
    }

    /// What a drop does. `mask` is the dragging source mask after the system applied the modifiers
    /// (⌥ → `.copy`, ⌘ → `.generic`).
    static func action(objects: [DraggedObject], hasFiles: Bool, target: Location, mask: NSDragOperation) -> Action {
        if objects.isEmpty { return hasFiles ? .upload : .reject }
        // Other accounts would copy via this Mac, which isn't part of this build.
        guard objects.allSatisfy({ $0.accountID == target.accountID }) else { return .reject }
        let sameBucket = objects.allSatisfy { $0.bucket == target.bucket }
        // A folder can't go into itself or one of its subfolders.
        if sameBucket, objects.contains(where: { $0.isFolder && target.prefix.hasPrefix($0.key) }) { return .reject }
        let action: Action
        if mask == .copy {
            action = .copy
        } else if mask == .generic {
            action = .move
        } else {
            action = sameBucket ? .move : .copy
        }
        // Moving items into the folder they're already in does nothing.
        if action == .move, sameBucket, objects.allSatisfy({ parent(of: $0) == target.prefix }) { return .reject }
        return action
    }

    static func parent(of object: DraggedObject) -> String {
        object.isFolder ? PathParser.parent(of: object.key) : RemotePaths.parent(of: object.key)
    }

    static func dragOperation(_ action: Action) -> NSDragOperation {
        switch action {
        case .upload, .copy: .copy
        case .move: .move
        case .reject: []
        }
    }
}

extension BrowserState {
    /// The drop target for the current folder of this window (spec 12.1: background / file rows = current folder).
    func dropLocation(prefix: String? = nil) -> Location? {
        guard let location else { return nil }
        return Location(accountID: location.accountID, bucket: location.bucket, prefix: prefix ?? actionPrefix)
    }

    func dropAction(_ info: NSDraggingInfo, to target: Location) -> DropRules.Action {
        let pasteboard = info.draggingPasteboard
        return DropRules.action(objects: DraggedObject.read(pasteboard), hasFiles: FinderPasteboard.fileURLs(pasteboard) != nil,
                                target: target, mask: info.draggingSourceOperationMask)
    }

    /// Performs a drop of Finder files (upload) or of objects from this app (copy / move).
    @discardableResult
    func performDrop(_ pasteboard: NSPasteboard, mask: NSDragOperation, to target: Location) -> Bool {
        let objects = DraggedObject.read(pasteboard)
        switch DropRules.action(objects: objects, hasFiles: FinderPasteboard.fileURLs(pasteboard) != nil, target: target, mask: mask) {
        case .upload:
            guard let files = FinderPasteboard.fileURLs(pasteboard) else { return false }
            if NSEvent.modifierFlags.contains(.option) {
                uploadWithOptions(files, to: target)
            } else {
                upload(files, options: UploadDefaults.effective(accountID: target.accountID, bucket: target.bucket), to: target)
            }
            return true
        case .copy, .move:
            let move = DropRules.action(objects: objects, hasFiles: false, target: target, mask: mask) == .move
            let byBucket = Dictionary(grouping: objects, by: \.bucket)
            for (bucket, group) in byBucket {
                transferItems(accountID: target.accountID, sourceBucket: bucket,
                              keys: group.filter { !$0.isFolder }.map(\.key), folders: group.filter(\.isFolder).map(\.key),
                              to: target, move: move)
            }
            return true
        case .reject:
            return false
        }
    }

    /// A pasteboard writer for a dragged row: file promise (Finder), object reference (in-app), S3 URI (text).
    func pasteboardWriter(for item: BrowserItem) -> NSPasteboardWriting? {
        guard let location else { return nil }
        switch item.kind {
        case .folder, .object, .versionGroup:
            if item.kind == .versionGroup && item.isDeleted { return nil }
        default:
            return nil
        }
        let object = DraggedObject(accountID: location.accountID, bucket: location.bucket, key: item.key, isFolder: item.isFolder)
        let type = item.isFolder ? UTType.folder : (FileKind.type(forName: item.name) ?? .data)
        let provider = ObjectPromiseProvider(fileType: type.identifier, delegate: ObjectPromiseDelegate.shared)
        provider.object = object
        provider.fileName = item.name
        provider.isArchived = item.isArchived
        return provider
    }
}

// MARK: - File promises (app → Finder)

/// File promise for one object or folder; also carries the object reference and its S3 URI as text.
final class ObjectPromiseProvider: NSFilePromiseProvider {
    var object: DraggedObject?
    var fileName = ""
    var isArchived = false

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types = super.writableTypes(for: pasteboard)
        types.append(DraggedObject.pasteboardType)
        types.append(.string)
        return types
    }

    override func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        if type == DraggedObject.pasteboardType || type == .string { return [] }
        return super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        guard let object else { return super.pasteboardPropertyList(forType: type) }
        switch type {
        case DraggedObject.pasteboardType: return try? JSONEncoder().encode(object)
        case .string: return "s3://\(object.bucket)/\(object.key)"
        default: return super.pasteboardPropertyList(forType: type)
        }
    }
}

/// Hands promised files to the engine. Promises dropped together become one download job (spec 6.2).
final class ObjectPromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    static let shared = ObjectPromiseDelegate()
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        queue.name = "Bucketeer.filePromises"
        return queue
    }()

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (filePromiseProvider as? ObjectPromiseProvider)?.fileName ?? "Untitled"
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { queue }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping ((any Error)?) -> Void) {
        let completion = PromiseCompletion(handler: completionHandler)
        guard let provider = filePromiseProvider as? ObjectPromiseProvider, let object = provider.object else {
            completion.finish(CocoaError(.fileWriteUnknown))
            return
        }
        let archived = provider.isArchived
        Task { @MainActor in
            PromiseBatcher.add(object, archived: archived, destination: url, completion: completion)
        }
    }
}

/// `completionHandler` of a file promise (not Sendable in the SDK).
final class PromiseCompletion: @unchecked Sendable {
    private let handler: ((any Error)?) -> Void
    private let lock = NSLock()
    private var done = false

    init(handler: @escaping ((any Error)?) -> Void) { self.handler = handler }

    /// `nil` = success.
    func finish(_ error: (any Error)?) {
        let first = lock.withLock { () -> Bool in
            defer { done = true }
            return !done
        }
        guard first else { return }
        handler(error)
    }
}

/// Collects promises written within a moment of each other into the same folder, then starts one job.
@MainActor
enum PromiseBatcher {
    private struct Pending {
        var objects: [DraggedObject] = []
        var completions: [PromiseCompletion] = []
        var skippedArchived = 0
    }

    private static var pending: [URL: Pending] = [:]

    static func add(_ object: DraggedObject, archived: Bool, destination url: URL, completion: PromiseCompletion) {
        let folder = url.deletingLastPathComponent()
        let isNew = pending[folder] == nil
        if archived {
            pending[folder, default: Pending()].skippedArchived += 1
            completion.finish(CocoaError(.fileReadNoPermission))
        } else {
            pending[folder, default: Pending()].objects.append(object)
            pending[folder, default: Pending()].completions.append(completion)
        }
        guard isNew else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            flush(folder)
        }
    }

    private static func flush(_ folder: URL) {
        guard let batch = pending.removeValue(forKey: folder) else { return }
        if batch.skippedArchived > 0 {
            TransferWindows.frontBrowser?.showToast(
                batch.skippedArchived == 1 ? String(localized: "1 archived item was skipped")
                                           : String(localized: "\(batch.skippedArchived) archived items were skipped"),
                canUndo: false)
        }
        guard let first = batch.objects.first else { return }
        let service = AppModel.shared.transfers
        Task {
            do {
                // The drop destination comes with a sandbox extension for this folder.
                let id = try await service.download(accountID: first.accountID, bucket: first.bucket,
                                                    keys: batch.objects.filter { !$0.isFolder }.map(\.key),
                                                    prefixes: batch.objects.filter(\.isFolder).map(\.key),
                                                    to: .folder(folder))
                var result: TransferJobSnapshot?
                if let id { result = await service.waitUntilSettled(id) }
                let ok = result?.state == .completed && result?.failedItems == 0
                for completion in batch.completions {
                    completion.finish(ok ? nil : (result?.error.map { NSError(domain: "Bucketeer", code: 1, userInfo: [NSLocalizedDescriptionKey: $0.message]) }
                        ?? CocoaError(.fileWriteUnknown)))
                }
            } catch {
                for completion in batch.completions { completion.finish(error) }
            }
        }
    }
}

// MARK: - Spring-loading

/// Opens a folder when a drag hovers over it for about a second (spec 12.1).
@MainActor
final class SpringLoader {
    private var target: String?
    private var timer: Timer?

    func hover(_ id: String?, action: @escaping @MainActor () -> Void) {
        guard id != target else { return }
        cancel()
        target = id
        guard id != nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.target = nil
                self?.timer = nil
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                action()
            }
        }
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        target = nil
    }
}

// MARK: - SwiftUI drop targets (path bar segments, sidebar buckets)

/// Drop delegate for SwiftUI targets. Reads the drag pasteboard directly so in-app objects, Finder files and the
/// ⌥ / ⌘ modifiers follow the same rules as the table.
struct LocationDropDelegate: DropDelegate {
    let browser: BrowserState
    let target: Location
    @Binding var isTargeted: Bool
    /// Spring-loading (open the bucket / folder after hovering).
    var springLoad: (() -> Void)?
    let spring: SpringLoader

    static let types: [UTType] = [.fileURL, .utf8PlainText]

    private var pasteboard: NSPasteboard { NSPasteboard(name: .drag) }

    private func action() -> DropRules.Action {
        let pasteboard = self.pasteboard
        let flags = NSEvent.modifierFlags
        let mask: NSDragOperation = flags.contains(.option) ? .copy : flags.contains(.command) ? .generic : [.copy, .move, .generic]
        return DropRules.action(objects: DraggedObject.read(pasteboard), hasFiles: FinderPasteboard.fileURLs(pasteboard) != nil,
                                target: target, mask: mask)
    }

    func validateDrop(info: DropInfo) -> Bool { action() != .reject }

    func dropEntered(info: DropInfo) {
        isTargeted = action() != .reject
        if let springLoad {
            spring.hover("\(target.bucket)/\(target.prefix)") { springLoad() }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        switch action() {
        case .move: DropProposal(operation: .move)
        case .copy, .upload: DropProposal(operation: .copy)
        case .reject: DropProposal(operation: .forbidden)
        }
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
        spring.cancel()
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        spring.cancel()
        let flags = NSEvent.modifierFlags
        let mask: NSDragOperation = flags.contains(.option) ? .copy : flags.contains(.command) ? .generic : [.copy, .move, .generic]
        return browser.performDrop(pasteboard, mask: mask, to: target)
    }
}

extension View {
    /// Makes a view a drop target for uploads and in-app moves/copies into `target`, highlighted while targeted.
    /// `springLoad` runs after hovering for about a second (opens the bucket or folder).
    func locationDropTarget(browser: BrowserState, target: Location?, springLoad: (() -> Void)? = nil) -> some View {
        modifier(LocationDropModifier(browser: browser, target: target, springLoad: springLoad))
    }
}

private struct LocationDropModifier: ViewModifier {
    let browser: BrowserState
    let target: Location?
    let springLoad: (() -> Void)?
    @State private var isTargeted = false
    @State private var spring = SpringLoader()

    func body(content: Content) -> some View {
        if let target {
            content
                .onDrop(of: LocationDropDelegate.types,
                        delegate: LocationDropDelegate(browser: browser, target: target, isTargeted: $isTargeted,
                                                       springLoad: springLoad, spring: spring))
                .background(RoundedRectangle(cornerRadius: 5).fill(isTargeted ? Color.accentColor.opacity(0.22) : .clear))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(isTargeted ? Color.accentColor : .clear, lineWidth: 2))
        } else {
            content
        }
    }
}
