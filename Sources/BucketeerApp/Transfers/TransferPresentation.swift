import BucketeerCore
import BucketeerTransfer
import Foundation
import SwiftUI

/// Texts for job rows, status lines and prompts (spec 6.3, 6.8). Pure functions of snapshots — unit-tested.
enum TransferPresentation {
    enum Tone: Equatable { case normal, warning, error }

    // MARK: Names

    /// Row title: the file or folder name, “thumbnails — 1,204 items”, or “12 items”.
    static func name(_ job: TransferJobSnapshot) -> String {
        let base: String
        var isFolder = false
        switch job.spec {
        case .upload(let spec):
            if spec.sources.count == 1 {
                base = spec.sources[0].url.lastPathComponent
                isFolder = job.totalItems > 1 || (job.totalItems == 1 && job.items1IsNested)
            } else {
                base = String(localized: "\(spec.sources.count) items")
            }
        case .download(let spec):
            if spec.entries.count == 1 {
                base = RemotePaths.lastComponent(of: spec.entries[0].key).nilIfEmpty ?? spec.bucket
                isFolder = spec.entries[0].isPrefix
            } else {
                base = String(localized: "\(spec.entries.count) items")
            }
        case .copy(let spec):
            if spec.entries.count == 1 {
                base = RemotePaths.lastComponent(of: spec.entries[0].source.key)
                isFolder = spec.entries[0].source.isPrefix
            } else {
                base = String(localized: "\(spec.entries.count) items")
            }
        case .delete(let spec):
            if spec.entries.count == 1 {
                base = RemotePaths.lastComponent(of: spec.entries[0].key).nilIfEmpty ?? spec.bucket
                isFolder = spec.entries[0].isPrefix
            } else {
                base = String(localized: "\(spec.entries.count) items")
            }
        }
        if isFolder, job.totalItems > 0 {
            return job.totalItems == 1 ? String(localized: "\(base) — 1 item") : String(localized: "\(base) — \(Format.count(job.totalItems)) items")
        }
        return base
    }

    /// True for a single-file rename within a folder (copy + delete with the same parent).
    static func isRename(_ spec: CopySpec) -> Bool {
        guard spec.isMove, spec.sourceBucket == spec.destinationBucket, spec.entries.count == 1 else { return false }
        let entry = spec.entries[0]
        return RemotePaths.parent(of: entry.source.key) == RemotePaths.parent(of: entry.destination)
    }

    static func symbol(_ job: TransferJobSnapshot) -> String {
        switch job.kind {
        case .upload: "arrow.up.circle"
        case .download: "arrow.down.circle"
        case .open: "arrow.down.doc"
        case .copy: "doc.on.doc"
        case .move: if case .copy(let spec) = job.spec, isRename(spec) { "pencil.circle" } else { "arrow.right.circle" }
        case .delete: "trash.circle"
        }
    }

    /// “To acme-prod-assets/web/images”, “From Lab MinIO/dev-uploads”, “Downloaded to Downloads”.
    static func route(_ job: TransferJobSnapshot, accountName: String?) -> String {
        let account = accountName.map { "\($0)/" } ?? ""
        switch job.spec {
        case .upload(let spec):
            return String(localized: "To \(account)\(spec.bucket)/\(spec.prefix)").trimmingSlash
        case .download(let spec):
            let from = spec.entries.count == 1 ? RemotePaths.parent(of: spec.entries[0].key) : ""
            if job.kind == .open { return String(localized: "From \(account)\(spec.bucket)/\(from)").trimmingSlash }
            return String(localized: "From \(account)\(spec.bucket)/\(from) to “\(displayFolder(spec.destination.path))”").replacingOccurrences(of: "/ to", with: " to")
        case .copy(let spec):
            if isRename(spec) {
                return String(localized: "Renamed to “\(RemotePaths.lastComponent(of: spec.entries[0].destination))”")
            }
            let destination = spec.entries.count == 1 ? RemotePaths.parent(of: spec.entries[0].destination) : ""
            return String(localized: "To \(account)\(spec.destinationBucket)/\(destination)").trimmingSlash
        case .delete(let spec):
            return String(localized: "From \(account)\(spec.bucket)")
        }
    }

    static func displayFolder(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        if let downloads = try? EngineTransferService.downloadsFolder(),
           url.standardizedFileURL.resolvingSymlinksInPath().path == downloads.standardizedFileURL.resolvingSymlinksInPath().path {
            return String(localized: "Downloads")
        }
        return url.lastPathComponent
    }

    // MARK: Status line

    /// The grey (or red / yellow) line under the name.
    static func status(_ job: TransferJobSnapshot, single item: TransferItemSnapshot? = nil) -> (text: String, tone: Tone) {
        let bytes = "\(Format.size(job.transferredBytes)) of \(Format.size(job.totalBytes))"
        let multi = job.totalItems > 1
        let done = job.completedItems + job.skippedItems
        switch job.state {
        case .queued:
            return (String(localized: "Waiting"), .normal)
        case .preparing:
            if job.preparedItems > 0 {
                return (String(localized: "Waiting — counting items… \(Format.count(job.preparedItems))"), .normal)
            }
            return (String(localized: "Waiting — counting items…"), .normal)
        case .running:
            if job.isAwaitingDecision {
                return (String(localized: "Needs attention — an item with the same name already exists"), .warning)
            }
            if job.kind == .delete {
                return (String(localized: "Deleting \(Format.count(done)) of \(Format.count(job.totalItems))"), .normal)
            }
            if multi {
                var text = "\(verb(job)) \(Format.count(done)) of \(Format.count(job.totalItems))"
                if job.failedItems > 0 { text += " — " + String(localized: "\(job.failedItems) failed") }
                if job.speed > 1 { text += " — \(speed(job.speed))" }
                return (text, .normal)
            }
            var text = job.totalBytes > 0 ? bytes : verb(job)
            if job.speed > 1 { text += " — \(speed(job.speed))" }
            if let remaining = job.estimatedTimeRemaining { text += " — \(timeRemaining(remaining))" }
            return (text, .normal)
        case .paused:
            if job.pauseReason == .encryptionRejected {
                return (String(localized: "Paused — the server rejected the encryption settings"), .warning)
            }
            return (job.totalBytes > 0 ? String(localized: "Paused — \(bytes)") : String(localized: "Paused"), .normal)
        case .interrupted:
            if multi {
                return (String(localized: "Interrupted — \(Format.count(done)) of \(Format.count(job.totalItems)) \(pastTense(job))"), .normal)
            }
            var text = job.totalBytes > 0 ? String(localized: "Interrupted — \(bytes)") : String(localized: "Interrupted")
            if let item, let completed = item.completedParts, let total = item.totalParts, completed > 0 {
                text += " · " + String(localized: "\(completed) of \(total) parts already on the server")
            }
            return (text, .normal)
        case .needsAccess:
            if case .download(let spec) = job.spec {
                return (String(localized: "Needs access — Bucketeer can’t write to “\(abbreviate(spec.destination.path))” any more"), .warning)
            }
            return (String(localized: "Needs access to the source file"), .warning)
        case .needsSignIn:
            return (String(localized: "Sign-in required — the transfer continues after you sign in again"), .warning)
        case .failed:
            return (errorLine(job.error, job: job), .error)
        case .cancelled:
            if job.kind == .delete, job.completedItems > 0 {
                return (String(localized: "Stopped. \(Format.count(job.completedItems)) of \(Format.count(job.totalItems)) objects were already deleted."), .normal)
            }
            return (String(localized: "Stopped"), .normal)
        case .completed:
            if job.itemsWithChangedLocalFile > 0 {
                return (String(localized: "Can’t resume — the local file changed since the upload started"), .warning)
            }
            if job.failedItems > 0 {
                return (job.failedItems == 1 ? String(localized: "Completed with 1 error") : String(localized: "Completed with \(job.failedItems) errors"), .warning)
            }
            return (completedLine(job), .normal)
        }
    }

    static func completedLine(_ job: TransferJobSnapshot) -> String {
        let when = job.finishedAt.map { Calendar.current.isDateInToday($0) ? "" : Calendar.current.isDateInYesterday($0) ? String(localized: " yesterday") : "" } ?? ""
        var text: String
        switch job.spec {
        case .upload(let spec):
            text = "\(Format.size(job.totalBytes)) — " + String(localized: "Uploaded\(when) to \(spec.bucket)")
        case .download(let spec):
            if job.kind == .open {
                text = "\(Format.size(job.totalBytes)) — " + String(localized: "Opened")
            } else {
                text = "\(Format.size(job.totalBytes)) — " + String(localized: "Downloaded\(when) to \(displayFolder(spec.destination.path))")
            }
        case .copy(let spec):
            if isRename(spec) {
                // Same wording as the route of a running rename (review N3-1).
                text = String(localized: "Renamed to “\(RemotePaths.lastComponent(of: spec.entries[0].destination))”")
            } else {
                let destination = spec.destinationBucket + "/" + (spec.entries.count == 1 ? RemotePaths.parent(of: spec.entries[0].destination) : "")
                let target = destination.hasSuffix("/") ? String(destination.dropLast()) : destination
                switch (spec.isMove, job.completedItems == 1) {
                case (true, true): text = String(localized: "Moved to \(target)")
                case (true, false): text = String(localized: "Moved \(Format.count(job.completedItems)) items to \(target)")
                case (false, true): text = String(localized: "Copied to \(target)")
                case (false, false): text = String(localized: "Copied \(Format.count(job.completedItems)) items to \(target)")
                }
            }
        case .delete:
            text = job.completedItems == 1 ? String(localized: "Deleted 1 object") : String(localized: "Deleted \(Format.count(job.completedItems)) objects")
        }
        if job.skippedItems > 0 { text += " — " + String(localized: "\(job.skippedItems) skipped") }
        return text
    }

    /// “Access Denied — you can’t write to “acme-backups”” style (spec 6.3).
    static func errorLine(_ info: TransferErrorInfo?, job: TransferJobSnapshot) -> String {
        guard let info else { return String(localized: "Failed") }
        let bucket: String = switch job.spec {
        case .upload(let spec): spec.bucket
        case .download(let spec): spec.bucket
        case .copy(let spec): spec.destinationBucket
        case .delete(let spec): spec.bucket
        }
        switch info.code {
        case "AccessDenied", "AllAccessDisabled":
            switch job.kind {
            case .upload, .copy, .move: return String(localized: "Access Denied — you can’t write to “\(bucket)”")
            case .delete: return String(localized: "Access Denied — you can’t delete from “\(bucket)”")
            default: return String(localized: "Access Denied — you can’t read from “\(bucket)”")
            }
        case "NoSuchBucket": return String(localized: "The bucket “\(bucket)” doesn’t exist any more")
        case "NoSuchKey", "NotFound": return String(localized: "The item doesn’t exist any more")
        case "InvalidObjectState": return String(localized: "Archived — the object must be restored before download")
        case "Transport": return String(localized: "Connection lost — \(info.message)")
        default:
            return info.message.isEmpty ? (info.code ?? String(localized: "Failed")) : info.message
        }
    }

    /// Per-item line in the expanded job (“Connection lost — retried 3 times”, “Uploading — 61%”).
    static func itemStatus(_ snapshot: TransferItemSnapshot, job: TransferJobSnapshot) -> (text: String, tone: Tone) {
        let item = snapshot.item
        switch item.state {
        case .queued: return (String(localized: "Waiting"), .normal)
        case .running:
            let percent = item.totalBytes > 0 ? Int(Double(item.transferredBytes) / Double(item.totalBytes) * 100) : 0
            var text = "\(verb(job)) — \(percent)%"
            if let completed = snapshot.completedParts, let total = snapshot.totalParts {
                text += " — " + String(localized: "part \(min(total, completed + 1)) of \(total)")
            }
            return (text, .normal)
        case .completed: return (item.note ?? Format.size(item.totalBytes), .normal)
        case .skipped: return (String(localized: "Skipped"), .normal)
        case .cancelled: return (String(localized: "Stopped"), .normal)
        case .failed:
            if let error = item.error {
                if error.code == "InvalidObjectState" { return (String(localized: "Archived — skipped"), .error) }
                return (errorLine(error, job: job), .error)
            }
            return (String(localized: "Failed"), .error)
        case .needsAccess: return (String(localized: "Needs access to the source file"), .warning)
        case .localFileChanged: return (String(localized: "Can’t resume — the local file changed since the upload started"), .warning)
        }
    }

    static func verb(_ job: TransferJobSnapshot) -> String {
        switch job.kind {
        case .upload: String(localized: "Uploading")
        case .download, .open: String(localized: "Downloading")
        case .copy: String(localized: "Copying")
        case .move: String(localized: "Moving")
        case .delete: String(localized: "Deleting")
        }
    }

    static func pastTense(_ job: TransferJobSnapshot) -> String {
        switch job.kind {
        case .upload: String(localized: "uploaded")
        case .download, .open: String(localized: "downloaded")
        case .copy: String(localized: "copied")
        case .move: String(localized: "moved")
        case .delete: String(localized: "deleted")
        }
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        "\(Format.size(Int64(bytesPerSecond)))/s"
    }

    static func timeRemaining(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return String(localized: "about \(max(1, Int(seconds.rounded()))) seconds") }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return minutes == 1 ? String(localized: "about a minute") : String(localized: "about \(minutes) minutes") }
        let hours = Int((seconds / 3600).rounded())
        return hours == 1 ? String(localized: "about an hour") : String(localized: "about \(hours) hours")
    }

    static func abbreviate(_ path: String) -> String {
        guard let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir else { return path }
        let home = String(cString: dir)
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    /// Skipped archived items (spec 4.1: “12 archived items were skipped”).
    static func archivedNote(_ items: [TransferItemSnapshot]) -> String? {
        let count = items.filter { $0.item.error?.code == "InvalidObjectState" }.count
        guard count > 0 else { return nil }
        return count == 1 ? String(localized: "1 archived item was skipped") : String(localized: "\(count) archived items were skipped")
    }

    // MARK: Large operation (spec 5.7)

    struct LargeOperationText: Equatable {
        var title: String
        var explanation: String
        var verb: String
        var isIrreversible: Bool
    }

    static func largeOperation(kind: TransferJobKind, spec: TransferJobSpec?, versioned: Bool?) -> LargeOperationText {
        let large = String(localized: "This is a large operation.")
        switch spec {
        case .delete(let spec)?:
            let name = spec.entries.count == 1 ? (RemotePaths.lastComponent(of: spec.entries[0].key).nilIfEmpty ?? spec.bucket) : nil
            let title = name.map { String(localized: "Delete “\($0)”?") } ?? String(localized: "Delete \(spec.entries.count) items from “\(spec.bucket)”?")
            let irreversible = versioned != true || spec.allVersions
            let explanation = irreversible
                ? large + " " + String(localized: "This bucket isn’t versioned. Deleted objects can’t be recovered.")
                : large + " " + String(localized: "Deleting adds delete markers; you can restore the objects from their versions.")
            return LargeOperationText(title: title, explanation: explanation, verb: String(localized: "Delete"), isIrreversible: irreversible)
        case .upload(let spec)?:
            let target = spec.prefix.isEmpty ? spec.bucket : PathParser.lastSegment(spec.prefix)
            let title = spec.sources.count == 1
                ? String(localized: "Upload “\(spec.sources[0].url.lastPathComponent)” to “\(target)”?")
                : String(localized: "Upload \(spec.sources.count) items to “\(target)”?")
            return LargeOperationText(title: title, explanation: large, verb: String(localized: "Upload"), isIrreversible: false)
        case .download(let spec)?:
            let title = spec.entries.count == 1
                ? String(localized: "Download “\(RemotePaths.lastComponent(of: spec.entries[0].key).nilIfEmpty ?? spec.bucket)”?")
                : String(localized: "Download \(spec.entries.count) items?")
            return LargeOperationText(title: title, explanation: large, verb: String(localized: "Download"), isIrreversible: false)
        case .copy(let spec)?:
            if spec.entries.count == 1, isRename(spec) {
                let entry = spec.entries[0]
                let title = entry.source.isPrefix
                    ? String(localized: "Rename folder “\(RemotePaths.lastComponent(of: entry.source.key))” to “\(RemotePaths.lastComponent(of: entry.destination))”?")
                    : String(localized: "Rename “\(RemotePaths.lastComponent(of: entry.source.key))” to “\(RemotePaths.lastComponent(of: entry.destination))”?")
                return LargeOperationText(title: title,
                                          explanation: large + " " + (entry.source.isPrefix
                                              ? String(localized: "S3 renames a folder by copying every object and deleting the original. If it’s interrupted, some objects stay under the old name.")
                                              : String(localized: "S3 renames by copying the object and deleting the original.")),
                                          verb: String(localized: "Rename"), isIrreversible: false)
            }
            let destination = spec.entries.first.map { RemotePaths.parent(of: $0.destination) } ?? ""
            let target = destination.isEmpty ? spec.destinationBucket : PathParser.lastSegment(destination)
            let name = spec.entries.count == 1 ? "“\(RemotePaths.lastComponent(of: spec.entries[0].source.key))”"
                                               : String(localized: "\(spec.entries.count) items")
            if spec.isMove {
                return LargeOperationText(title: String(localized: "Move \(name) to “\(target)”?"),
                                          explanation: large + " " + String(localized: "S3 moves items by copying every object and deleting the original. If it’s interrupted, some objects stay in the old location."),
                                          verb: String(localized: "Move"), isIrreversible: false)
            }
            return LargeOperationText(title: String(localized: "Copy \(name) to “\(target)”?"), explanation: large,
                                      verb: String(localized: "Copy"), isIrreversible: false)
        case nil:
            return LargeOperationText(title: large, explanation: "", verb: String(localized: "Continue"), isIrreversible: kind == .delete)
        }
    }

    /// `≈ 368,800 (copy, delete, list)` — rounded, without prices (spec 5.7).
    static func requests(_ estimate: LargeOperationEstimate, kind: TransferJobKind) -> String {
        var parts: [String] = []
        if estimate.transferRequests > 0 {
            parts.append(kind == .upload ? String(localized: "upload") : String(localized: "download"))
        }
        if estimate.copyRequests > 0 { parts.append(String(localized: "copy")) }
        if estimate.deleteRequests > 0 { parts.append(String(localized: "delete")) }
        if estimate.listRequests > 0 { parts.append(String(localized: "list")) }
        let total = rounded(estimate.estimatedRequests)
        return parts.isEmpty ? "≈ \(Format.count(total))" : "≈ \(Format.count(total)) (\(parts.joined(separator: ", ")))"
    }

    /// Rounds to hundreds above 1,000 (it's an estimate: “≈ 368,800”).
    static func rounded(_ value: Int) -> Int {
        guard value >= 1000 else { return value }
        return (value + 50) / 100 * 100
    }
}

extension TransferJobSnapshot {
    /// Upload of a single folder: the one item has a path below the folder.
    fileprivate var items1IsNested: Bool {
        if case .upload(let spec) = spec, spec.sources.count == 1 {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: spec.sources[0].path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        return false
    }
}

extension String {
    fileprivate var trimmingSlash: String { hasSuffix("/") ? String(dropLast()) : self }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

extension TransferPresentation.Tone {
    var color: Color {
        switch self {
        case .normal: .secondary
        case .warning: .orange
        case .error: .red
        }
    }
}
