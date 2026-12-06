import AppKit
import BucketeerTransfer
import SwiftUI
import UserNotifications

// MARK: - Dock tile

/// Dock icon: progress bar while transferring, badge with the number of failed transfers (spec 6.6).
@MainActor
enum TransferDockTile {
    private static var progressView: DockProgressView?
    private static var lastBadge: String?
    private static var lastFraction: Double?

    static func update(snapshot: TransferSnapshot) {
        let tile = NSApp.dockTile
        let badge = snapshot.failedJobs > 0 ? "\(snapshot.failedJobs)" : nil
        if badge != lastBadge {
            tile.badgeLabel = badge
            lastBadge = badge
        }
        let fraction: Double? = snapshot.activeJobs > 0 ? snapshot.fractionCompleted : nil
        guard fraction.map({ Int($0 * 100) }) != lastFraction.map({ Int($0 * 100) }) || (fraction == nil) != (lastFraction == nil) else { return }
        lastFraction = fraction
        if let fraction {
            if progressView == nil {
                let view = DockProgressView(frame: NSRect(origin: .zero, size: tile.size))
                progressView = view
                tile.contentView = view
            }
            progressView?.fraction = fraction
        } else {
            tile.contentView = nil
            progressView = nil
        }
        tile.display()
    }
}

/// App icon with a progress bar along the bottom (like Finder's copy progress in the Dock).
final class DockProgressView: NSView {
    var fraction: Double = 0

    override func draw(_ dirtyRect: NSRect) {
        NSApp.applicationIconImage?.draw(in: bounds)
        let height = bounds.height * 0.11
        let bar = NSRect(x: bounds.width * 0.1, y: bounds.height * 0.08, width: bounds.width * 0.8, height: height)
        let track = NSBezierPath(roundedRect: bar, xRadius: height / 2, yRadius: height / 2)
        NSColor.black.withAlphaComponent(0.55).setFill()
        track.fill()
        let inset = bar.insetBy(dx: 2, dy: 2)
        var fill = inset
        fill.size.width = max(inset.height, inset.width * min(1, max(0, fraction)))
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: fill, xRadius: inset.height / 2, yRadius: inset.height / 2).fill()
    }
}

// MARK: - Notifications

/// User notifications when jobs finish in the background; failures always (spec 6.6). Permission is asked
/// the first time a notification would be shown.
@MainActor
enum TransferNotifications {
    private static var authorization: Bool?

    static func jobFinished(_ job: TransferJobSnapshot) {
        let failed = job.state == .failed || job.failedItems > 0
        let name = TransferPresentation.name(job)
        let line = TransferPresentation.status(job).text
        if failed {
            AccessibilityNotification.Announcement(String(localized: "\(name) failed")).post()
        } else {
            AccessibilityNotification.Announcement(String(localized: "\(name) finished")).post()
        }
        guard !NSApp.isActive else { return }
        // Bounce the Dock icon once when something finishes in the background.
        NSApp.requestUserAttention(.informationalRequest)
        let notify = UserDefaults.standard.bool(forKey: SettingsKey.notifyInBackground)
        guard failed || notify else { return }
        let title: String = switch (job.kind, failed) {
        case (.upload, false): String(localized: "Upload Finished")
        case (.download, false): String(localized: "Download Finished")
        case (.delete, false): String(localized: "Delete Finished")
        case (_, false): String(localized: "Transfer Finished")
        case (.upload, true): String(localized: "Upload Failed")
        case (.download, true): String(localized: "Download Failed")
        case (_, true): String(localized: "Transfer Failed")
        }
        post(title: title, body: "\(name) — \(line)", id: job.id.uuidString)
    }

    private static func post(title: String, body: String, id: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        Task {
            if authorization == nil {
                authorization = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
            }
            guard authorization == true else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.threadIdentifier = "transfers"
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }
}

// MARK: - Quitting

@MainActor
enum TransferQuitHandler {
    /// Spec 6.6: ask before quitting with active transfers, then stop the engine (jobs come back as Interrupted).
    static func shouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let service = AppModel.shared.transfers
        let active = service.jobs.filter { $0.state.isActive || $0.state == .queued }.filter { $0.kind != .open }.count
        if active > 0, ProcessInfo.processInfo.environment["BUCKETEER_DEBUG_QUIT_NOW"] != "1" {
            let alert = NSAlert()
            alert.messageText = String(localized: "Transfers are in progress.")
            alert.informativeText = active == 1
                ? String(localized: "Quitting pauses 1 transfer. It can be resumed next time you open Bucketeer.")
                : String(localized: "Quitting pauses \(active) transfers. They can be resumed next time you open Bucketeer.")
            alert.addButton(withTitle: String(localized: "Quit"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            #if DEBUG
            if let delay = Double(ProcessInfo.processInfo.environment["BUCKETEER_DEBUG_QUIT_AUTOCONFIRM"] ?? "") {
                let timer = Timer(timeInterval: delay, repeats: false) { _ in
                    MainActor.assumeIsolated { NSApp.stopModal(withCode: .alertFirstButtonReturn) }
                }
                RunLoop.main.add(timer, forMode: .modalPanel)
            }
            #endif
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        Task {
            await service.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
