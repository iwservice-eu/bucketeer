import AppKit
import BucketeerCore
import BucketeerTransfer
import SwiftUI

/// Questions the engine asks while a job runs: name conflicts (spec 5.5) and large operations (spec 5.7).
/// They appear as sheets on the front window, one at a time.
@MainActor
enum TransferPromptCenter {
    private static var busy = false

    /// Serialises prompts so two jobs never stack sheets on top of each other.
    private static func exclusive<T>(_ body: () async -> T) async -> T {
        while busy { try? await Task.sleep(for: .milliseconds(100)) }
        busy = true
        defer { busy = false }
        return await body()
    }

    // MARK: Conflicts

    static func resolveConflict(_ conflict: TransferConflict) async -> ConflictDecision {
        let service = AppModel.shared.transfers
        let job = await service.engine.jobSnapshot(conflict.jobID)
        var versioned: Bool?
        if conflict.isRemote, let job, let accountID = UUID(uuidString: job.accountID) {
            let bucket = conflict.container.split(separator: "/").first.map(String.init) ?? ""
            versioned = await AppModel.shared.session(accountID)?.loadVersioning(bucket: bucket) == .enabled
        }
        return await exclusive {
            let alert = NSAlert()
            alert.alertStyle = .warning
            let text = conflictText(conflict, versioned: versioned)
            alert.messageText = text.title
            alert.informativeText = text.message
            alert.addButton(withTitle: String(localized: "Keep Both"))
            let replace = alert.addButton(withTitle: String(localized: "Replace"))
            // Replacing in an unversioned bucket is the one answer here that can't be undone (review N2-4, spec 5.6).
            replace.hasDestructiveAction = conflict.isRemote && versioned != true
            alert.addButton(withTitle: String(localized: "Skip"))
            let stop = alert.addButton(withTitle: String(localized: "Stop"))
            stop.keyEquivalent = "\u{1b}"
            if conflict.pendingConflicts > 0 || (job?.totalItems ?? 0) > 1 {
                alert.showsSuppressionButton = true
                alert.suppressionButton?.title = conflict.pendingConflicts > 0
                    ? String(localized: "Apply to all (\(conflict.pendingConflicts + 1) conflicts)")
                    : String(localized: "Apply to all")
            }
            let response: NSApplication.ModalResponse
            if let window = SheetHost.hostWindow() {
                #if DEBUG
                DebugAutoAnswer.conflict(alert: alert, parent: window)
                #endif
                response = await alert.beginSheetModal(for: window)
            } else {
                response = alert.runModal()
            }
            let applyToAll = alert.suppressionButton?.state == .on
            let resolution: ConflictResolution = switch response {
            case .alertFirstButtonReturn: .keepBoth
            case .alertSecondButtonReturn: .replace
            case .alertThirdButtonReturn: .skip
            default: .stop
            }
            return ConflictDecision(resolution, applyToAll: applyToAll)
        }
    }

    /// Title and explanation of the conflict sheet (spec 5.5).
    static func conflictText(_ conflict: TransferConflict, versioned: Bool?) -> (title: String, message: String) {
        let trimmed = conflict.container.hasSuffix("/") ? String(conflict.container.dropLast()) : conflict.container
        let folder = conflict.isRemote ? (trimmed.split(separator: "/").last.map(String.init) ?? trimmed)
                                       : URL(fileURLWithPath: trimmed).lastPathComponent
        let title = String(localized: "An item named “\(conflict.name)” already exists in “\(folder)”.")
        let message: String
        if !conflict.isRemote {
            message = String(localized: "Replacing it overwrites the file on this Mac.")
        } else if versioned == true {
            message = String(localized: "The current version will be kept as a previous version.")
        } else {
            message = String(localized: "If you replace it, the old one can’t be recovered.")
        }
        return (title, message)
    }

    // MARK: Large operations

    static func confirmLargeOperation(_ prompt: LargeOperationPrompt) async -> Bool {
        let service = AppModel.shared.transfers
        if await service.isPreconfirmed(prompt.jobID) { return true }
        let job = await service.engine.jobSnapshot(prompt.jobID)
        var versioned: Bool?
        if case .delete(let spec)? = job?.spec, let accountID = job.flatMap({ UUID(uuidString: $0.accountID) }) {
            versioned = await AppModel.shared.session(accountID)?.loadVersioning(bucket: spec.bucket) == .enabled
        }
        let model = LargeOperationModel(prompt: prompt, text: TransferPresentation.largeOperation(kind: prompt.kind, spec: job?.spec,
                                                                                                    versioned: versioned))
        let confirmed = await exclusive {
            await SheetHost.present { finish in LargeOperationSheet(model: model, finish: finish) }
        }
        model.stop()
        if !confirmed { service.discardDeclined(prompt.jobID) }
        return confirmed
    }
}

/// Live numbers for the large-operation sheet, fed by the engine's estimate stream.
@MainActor @Observable
final class LargeOperationModel {
    let kind: TransferJobKind
    let text: TransferPresentation.LargeOperationText
    private(set) var estimate: LargeOperationEstimate
    @ObservationIgnored private var task: Task<Void, Never>?

    init(prompt: LargeOperationPrompt, text: TransferPresentation.LargeOperationText) {
        kind = prompt.kind
        self.text = text
        estimate = prompt.estimate
        let updates = prompt.updates
        task = Task { [weak self] in
            for await estimate in updates {
                self?.estimate = estimate
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

/// One summary sheet instead of the usual confirmation (spec 5.7, mockup 13).
struct LargeOperationSheet: View {
    let model: LargeOperationModel
    let finish: @MainActor (Bool) -> Void
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let estimate = model.estimate
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: model.text.isIrreversible ? "exclamationmark.triangle.fill" : "square.stack.3d.up")
                    .font(.largeTitle)
                    .symbolRenderingMode(.multicolor)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.text.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text(model.text.explanation).fixedSize(horizontal: false, vertical: true)
                }
            }
            LargeOperationNumbers(objects: estimate.objects, bytes: estimate.totalBytes,
                                  requests: TransferPresentation.requests(estimate, kind: model.kind),
                                  isComplete: estimate.isComplete)
            HStack(spacing: 4) {
                Text("Your storage provider may charge for requests. You can pause or stop it in Transfers.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Text("Warning shown above \(Format.count(AppSettings.largeOperationObjects)) objects or \(Format.size(AppSettings.largeOperationBytes)).")
                    .foregroundStyle(.secondary)
                // The link keeps the accent colour (review N3-2).
                Button("Change…") {
                    AppModel.shared.settingsTab = .general
                    openSettings()
                }
                .buttonStyle(.link)
            }
            .font(.caption)
            HStack {
                if !estimate.isComplete { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { finish(false) }
                    .keyboardShortcut(.cancelAction)
                if model.text.isIrreversible {
                    Button(model.text.verb, role: .destructive) { finish(true) }
                } else {
                    Button(model.text.verb) { finish(true) }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// `Objects` · `Total size` · `Estimated requests`, growing live while counting (“at least 10,000…”).
struct LargeOperationNumbers: View {
    var objects: Int
    var bytes: Int64
    var requests: String
    var isComplete: Bool

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            GridRow {
                Text("Objects").foregroundStyle(.secondary)
                Text(isComplete ? Format.count(objects) : String(localized: "at least \(Format.count(objects))…")).monospacedDigit()
            }
            GridRow {
                Text("Total size").foregroundStyle(.secondary)
                Text(isComplete ? Format.size(bytes) : String(localized: "at least \(Format.size(bytes))…")).monospacedDigit()
            }
            GridRow {
                Text("Estimated requests").foregroundStyle(.secondary)
                Text(requests).monospacedDigit()
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Presenting SwiftUI sheets from model code

/// Attaches a SwiftUI view as a sheet to the front window (or shows it as a small window when none is open).
@MainActor
enum SheetHost {
    private final class Once { var done = false }

    /// The window prompts attach to: the key window if it's an ordinary window, else a browser or the Transfers window.
    static func hostWindow() -> NSWindow? {
        func usable(_ window: NSWindow?) -> NSWindow? {
            guard let window, window.isVisible, !window.isSheet, window.styleMask.contains(.titled),
                  !(window is NSPanel) else { return nil }
            return window
        }
        return usable(NSApp.keyWindow) ?? usable(NSApp.mainWindow) ?? usable(TransferWindows.frontBrowser?.window)
            ?? NSApp.orderedWindows.compactMap(usable).first
    }

    static func present<Content: View>(_ makeContent: (@escaping @MainActor (Bool) -> Void) -> Content) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = Once()
            let parent = hostWindow()
            let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300), styleMask: [.titled],
                                 backing: .buffered, defer: true)
            sheet.isReleasedWhenClosed = false
            let finish: @MainActor (Bool) -> Void = { result in
                guard !once.done else { return }
                once.done = true
                if let parent, sheet.sheetParent != nil { parent.endSheet(sheet) } else { sheet.close() }
                continuation.resume(returning: result)
            }
            #if DEBUG
            DebugAutoAnswer.sheet(finish)
            #endif
            SheetSizing.host(makeContent(finish), in: sheet)
            if let parent {
                parent.beginSheet(sheet)
            } else {
                sheet.center()
                sheet.makeKeyAndOrderFront(nil)
                NSApp.activate()
            }
        }
    }
}

#if DEBUG
/// Answers prompts automatically for scripted runs: `BUCKETEER_DEBUG_CONFLICT_ANSWER=keepBoth|replace|skip|stop`
/// (`+all` ticks “Apply to all”), `BUCKETEER_DEBUG_SHEET_ANSWER=confirm|cancel`, after `BUCKETEER_DEBUG_PROMPT_DELAY` seconds (default 4).
@MainActor
enum DebugAutoAnswer {
    static var delay: Double { Double(ProcessInfo.processInfo.environment["BUCKETEER_DEBUG_PROMPT_DELAY"] ?? "") ?? 4 }

    static func conflict(alert: NSAlert, parent: NSWindow) {
        guard let answer = ProcessInfo.processInfo.environment["BUCKETEER_DEBUG_CONFLICT_ANSWER"] else { return }
        Task {
            try? await Task.sleep(for: .seconds(delay))
            if answer.hasSuffix("+all") { alert.suppressionButton?.state = .on }
            let code: NSApplication.ModalResponse = switch answer.split(separator: "+").first {
            case "keepBoth": .alertFirstButtonReturn
            case "replace": .alertSecondButtonReturn
            case "skip": .alertThirdButtonReturn
            default: NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1)
            }
            TransferDebugHooks.log("conflict “\(alert.messageText)” → \(answer)")
            parent.endSheet(alert.window, returnCode: code)
        }
    }

    static func sheet(_ finish: @escaping @MainActor (Bool) -> Void) {
        guard let answer = ProcessInfo.processInfo.environment["BUCKETEER_DEBUG_SHEET_ANSWER"] else { return }
        Task {
            try? await Task.sleep(for: .seconds(delay))
            TransferDebugHooks.log("sheet → \(answer)")
            finish(answer == "confirm")
        }
    }
}
#endif
