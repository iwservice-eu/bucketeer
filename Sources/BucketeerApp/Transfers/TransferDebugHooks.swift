#if DEBUG
import AppKit
import BucketeerTransfer
import Foundation

/// Launch hooks for exercising transfers in debug builds (run after `BUCKETEER_DEBUG_LOCATION` / `_SELECT`):
///
/// - `BUCKETEER_DEBUG_UPLOAD=/path:/path` — upload to the current folder (`BUCKETEER_DEBUG_UPLOAD_OPTIONS=1`: options sheet).
/// - `BUCKETEER_DEBUG_DROP_FILES=/path:/path` — simulated Finder drop (`BUCKETEER_DEBUG_DROP_TARGET=prefix/`, default current folder).
/// - `BUCKETEER_DEBUG_DROP_OBJECTS=key:folder/` — simulated in-app drop of objects of the current bucket
///   (`BUCKETEER_DEBUG_DROP_BUCKET`, `BUCKETEER_DEBUG_DROP_TARGET`, `BUCKETEER_DEBUG_DROP_MASK=copy|move|default`).
/// - `BUCKETEER_DEBUG_PROMISE=/folder` — fulfils file promises of the selected rows into the folder (drag to Finder).
/// - `BUCKETEER_DEBUG_TRANSFER_ACTION=download|downloadVersion|open|copyPaste` (`BUCKETEER_DEBUG_PASTE_TO=prefix/`).
/// - `BUCKETEER_DEBUG_TRANSFERS=window|popover` — show the Transfers window or popover
///   (`BUCKETEER_DEBUG_TRANSFERS_WIDTH=520` resizes the window).
/// - `BUCKETEER_DEBUG_TRANSFER_DELAY=seconds` — wait before running the hooks (default 2.5).
/// - `BUCKETEER_DEBUG_QUIT_NOW=1` — quit without the “Transfers are in progress” alert.
/// Results are logged to stderr (`open --stderr <file>`).
@MainActor
enum TransferDebugHooks {
    static var openTransfers: (() -> Void)?
    private static var consumed = false

    static func log(_ text: String) {
        FileHandle.standardError.write(Data("[TransferDebug] \(text)\n".utf8))
    }

    static func apply(to browser: BrowserState) {
        let env = ProcessInfo.processInfo.environment
        guard !consumed, env.keys.contains(where: { $0.hasPrefix("BUCKETEER_DEBUG_") }) else { return }
        consumed = true
        let delay = Double(env["BUCKETEER_DEBUG_TRANSFER_DELAY"] ?? "") ?? 2.5
        Task {
            try? await Task.sleep(for: .seconds(delay))
            await run(env, browser: browser)
        }
    }

    private static func paths(_ value: String) -> [URL] {
        value.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
    }

    private static func run(_ env: [String: String], browser: BrowserState) async {
        if env["BUCKETEER_DEBUG_TRANSFER_ACTION"] == "resumeAll" {
            log("resume all")
            AppModel.shared.transfers.resumeAll()
        }
        guard let location = browser.location else {
            if env["BUCKETEER_DEBUG_TRANSFERS"] == "window" { openTransfers?() }
            return
        }
        let target = Location(accountID: location.accountID, bucket: location.bucket,
                              prefix: env["BUCKETEER_DEBUG_DROP_TARGET"] ?? browser.actionPrefix)
        if let value = env["BUCKETEER_DEBUG_UPLOAD"] {
            let urls = paths(value)
            log("upload \(urls.map(\.path)) → \(target.bucket)/\(browser.actionPrefix)")
            if env["BUCKETEER_DEBUG_UPLOAD_OPTIONS"] == "1" {
                browser.uploadWithOptions(urls)
            } else {
                browser.upload(urls, options: UploadDefaults.effective(accountID: location.accountID, bucket: location.bucket))
            }
        }
        if let value = env["BUCKETEER_DEBUG_DROP_FILES"] {
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("BucketeerDebugDrop-\(UUID().uuidString)"))
            pasteboard.clearContents()
            pasteboard.writeObjects(paths(value) as [NSURL])
            let ok = browser.performDrop(pasteboard, mask: .copy, to: target)
            log("drop files \(value) → \(target.bucket)/\(target.prefix): \(ok)")
            pasteboard.releaseGlobally()
        }
        if let value = env["BUCKETEER_DEBUG_DROP_OBJECTS"] {
            let bucket = env["BUCKETEER_DEBUG_DROP_BUCKET"] ?? location.bucket
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("BucketeerDebugDrop-\(UUID().uuidString)"))
            pasteboard.clearContents()
            let items = value.split(separator: ":").map { key -> NSPasteboardItem in
                let item = NSPasteboardItem()
                let object = DraggedObject(accountID: location.accountID, bucket: bucket, key: String(key), isFolder: key.hasSuffix("/"))
                item.setData((try? JSONEncoder().encode(object)) ?? Data(), forType: DraggedObject.pasteboardType)
                item.setString("s3://\(bucket)/\(key)", forType: .string)
                return item
            }
            pasteboard.writeObjects(items)
            let mask: NSDragOperation = switch env["BUCKETEER_DEBUG_DROP_MASK"] {
            case "copy": .copy
            case "move": .generic
            default: [.copy, .move, .generic]
            }
            let action = DropRules.action(objects: DraggedObject.read(pasteboard), hasFiles: false, target: target, mask: mask)
            let ok = browser.performDrop(pasteboard, mask: mask, to: target)
            log("drop objects \(value) from \(bucket) → \(target.bucket)/\(target.prefix): \(action) \(ok)")
            pasteboard.releaseGlobally()
        }
        if let value = env["BUCKETEER_DEBUG_PROMISE"] {
            let folder = URL(fileURLWithPath: value, isDirectory: true)
            for item in browser.selectedItems {
                guard let provider = browser.pasteboardWriter(for: item) as? ObjectPromiseProvider else { continue }
                let name = ObjectPromiseDelegate.shared.filePromiseProvider(provider, fileNameForType: provider.fileType)
                let url = folder.appending(path: name)
                log("promise \(item.key) → \(url.path)")
                ObjectPromiseDelegate.shared.filePromiseProvider(provider, writePromiseTo: url) { error in
                    Task { @MainActor in log("promise \(name) finished: \(error.map { "\($0)" } ?? "ok")") }
                }
            }
        }
        switch env["BUCKETEER_DEBUG_TRANSFER_ACTION"] {
        case "download":
            log("download \(browser.selectedItems.map(\.key))")
            browser.download(browser.selectedItems)
        case "open":
            if let item = browser.selectedItems.first {
                log("open \(item.key)")
                browser.open(item)
            }
        case "copyPaste":
            browser.copySelection()
            if let prefix = env["BUCKETEER_DEBUG_PASTE_TO"] {
                browser.navigate(to: Location(accountID: location.accountID, bucket: env["BUCKETEER_DEBUG_PASTE_BUCKET"] ?? location.bucket,
                                              prefix: prefix))
                try? await Task.sleep(for: .seconds(1))
            }
            log("paste \(ObjectClipboard.current?.keys ?? []) \(ObjectClipboard.current?.folders ?? []) → \(browser.actionPrefix)")
            browser.paste(move: env["BUCKETEER_DEBUG_PASTE_MOVE"] == "1")
        default:
            break
        }
        if env["BUCKETEER_DEBUG_OPERATION_ANSWER"] == "confirm" {
            // Confirms the app's own confirmation sheet (rename folder / delete) once it appears.
            for _ in 0..<40 {
                if case .operation(let operation)? = browser.sheet {
                    try? await Task.sleep(for: .seconds(DebugAutoAnswer.delay))
                    log("operation sheet “\(operation.title)” → confirm")
                    browser.sheet = nil
                    operation.perform(operation)
                    break
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        switch env["BUCKETEER_DEBUG_TRANSFERS"] {
        case "window":
            openTransfers?()
            if let width = Double(env["BUCKETEER_DEBUG_TRANSFERS_WIDTH"] ?? "") {
                // Narrow-window check for the title/subtitle layout.
                try? await Task.sleep(for: .milliseconds(500))
                if let window = NSApp.windows.first(where: { $0.title == "Transfers" && $0.isVisible }) {
                    var frame = window.frame
                    frame.size.width = width
                    window.setFrame(frame, display: true)
                }
            }
        case "popover":
            browser.window?.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .milliseconds(300))
            AppModel.shared.transfers.requestPopoverForTesting()
        default: break
        }
    }
}
#endif
