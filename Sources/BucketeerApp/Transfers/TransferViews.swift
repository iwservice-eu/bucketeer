import AppKit
import BucketeerCore
import BucketeerTransfer
import SwiftUI

// MARK: - Toolbar item

/// Toolbar Transfers item: idle icon, aggregate progress ring while transferring, red dot on failures,
/// pause badge after interrupted transfers (spec 3.3, 6.4, 6.8).
struct TransfersToolbarButton: View {
    let browser: BrowserState
    @State private var showPopover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let service = AppModel.shared.transfers
        let summary = service.summary
        Button { showPopover.toggle() } label: {
            ZStack {
                // Inside the ring the glyph is smaller so it keeps ≥ 3 pt clear of it (review N2-3).
                Image(systemName: "arrow.up.arrow.down")
                    .font(summary.fractionCompleted == nil ? nil : .system(size: 10, weight: .semibold))
                    .animation(nil, value: summary.fractionCompleted == nil)
                if let fraction = summary.fractionCompleted {
                    Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 2).frame(width: 22, height: 22)
                    Circle().trim(from: 0, to: max(0.04, fraction))
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 22, height: 22)
                        // Reduce Motion: the ring jumps to the new value (review P2-16).
                        .animation(reduceMotion ? nil : .linear(duration: 0.25), value: fraction)
                }
            }
            .frame(width: 24, height: 22)
            .overlay(alignment: .topTrailing) {
                if summary.failedCount > 0 {
                    Circle().fill(.red).frame(width: 7, height: 7).offset(x: 3, y: -2)
                } else if summary.interruptedCount > 0 {
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white, Color.orange)
                        .offset(x: 4, y: -3)
                }
            }
        }
        .help("Transfers")
        .accessibilityLabel(accessibilityLabel(summary))
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            TransfersPopover { showPopover = false }
        }
        .onChange(of: service.popoverRequest) { _, _ in
            if browser.window?.isKeyWindow ?? false { showPopover = true }
        }
    }

    private func accessibilityLabel(_ summary: TransferSummary) -> String {
        var parts = [String(localized: "Transfers")]
        if summary.activeCount > 0 { parts.append(String(localized: "\(summary.activeCount) active")) }
        if let fraction = summary.fractionCompleted { parts.append(String(localized: "\(Int(fraction * 100)) percent")) }
        if summary.failedCount > 0 { parts.append(String(localized: "\(summary.failedCount) failed")) }
        if summary.interruptedCount > 0 { parts.append(String(localized: "\(summary.interruptedCount) interrupted")) }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Popover

/// Recent and active jobs (spec 6.4): header with Pause All / Clear, ~6 rows, footer with totals.
struct TransfersPopover: View {
    var close: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let service = AppModel.shared.transfers
        let jobs = Array(service.jobs.reversed())
        let summary = service.summary
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Transfers").font(.headline)
                Spacer()
                PauseResumeAllButton()
                Button("Clear") { service.clearFinished() }
                    .disabled(!jobs.contains { $0.state.isFinished })
            }
            .controlSize(.small)
            .padding(12)
            Divider()
            TransfersBanner(onReview: { showWindow() })
            if jobs.isEmpty {
                ContentUnavailableView("No Transfers", systemImage: "arrow.up.arrow.down",
                                       description: Text("Uploads, downloads and long operations appear here."))
                    .frame(height: 160)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(jobs.prefix(100)) { job in
                            TransferJobRow(job: job, compact: true)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                            Divider().padding(.leading, 44)
                        }
                    }
                }
                .frame(height: min(CGFloat(jobs.count) * 66, 380))
            }
            Divider()
            HStack {
                Text(footer(summary)).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button("Show Transfers Window") { showWindow() }
            }
            .font(.callout)
            .controlSize(.small)
            .padding(12)
        }
        .frame(width: 380)
    }

    private func footer(_ summary: TransferSummary) -> String {
        guard summary.activeCount > 0 else { return "" }
        let active = String(localized: "\(summary.activeCount) active")
        return summary.speed > 1 ? "\(active) · \(TransferPresentation.speed(summary.speed))" : active
    }

    private func showWindow() {
        close()
        openWindow(id: TransfersWindow.id)
    }
}

struct PauseResumeAllButton: View {
    var body: some View {
        let service = AppModel.shared.transfers
        if service.hasPausableJobs || !service.hasResumableJobs {
            Button("Pause All") { service.pauseAll() }.disabled(!service.hasPausableJobs)
        } else {
            Button("Resume All") { service.resumeAll() }
        }
    }
}

// MARK: - Banner (spec 6.8)

/// “3 transfers were interrupted when Bucketeer quit. Finished parts were kept.” [Review] [Resume All],
/// later “2 transfers need your attention”.
struct TransfersBanner: View {
    var onReview: (() -> Void)?

    var body: some View {
        let service = AppModel.shared.transfers
        let interrupted = service.summary.interruptedCount
        let attention = service.attentionCount
        if interrupted > 0 {
            banner(interrupted == 1
                   ? String(localized: "1 transfer was interrupted when Bucketeer quit. Finished parts were kept.")
                   : String(localized: "\(interrupted) transfers were interrupted when Bucketeer quit. Finished parts were kept."),
                   icon: "pause.circle", showResume: true)
        } else if service.resumeAllUsed, attention > 0 {
            banner(attention == 1 ? String(localized: "1 transfer needs your attention")
                                  : String(localized: "\(attention) transfers need your attention"),
                   icon: "exclamationmark.triangle", showResume: false)
        }
    }

    private func banner(_ text: String, icon: String, showResume: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(.orange)
                Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let onReview { Button("Review", action: onReview) }
                if showResume {
                    // No Return shortcut: the banner sits in a non-modal window, Return would resume every
                    // interrupted job (review N2-7). The menu keeps Window ▸ Resume All Transfers.
                    Button("Resume All") { AppModel.shared.transfers.resumeAll() }
                        .buttonStyle(.borderedProminent)
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.1))
            Divider()
        }
    }
}

// MARK: - Job row

/// One job (spec 6.3): icon, name, thin progress bar, status line, round buttons on the right.
struct TransferJobRow: View {
    let job: TransferJobSnapshot
    var compact: Bool
    /// The single item of one-file jobs (multipart part counts), when loaded.
    var singleItem: TransferItemSnapshot?
    @State private var showDetails = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let status = TransferPresentation.status(job, single: singleItem)
        HStack(alignment: .top, spacing: 10) {
            JobIcon(job: job).padding(.top, 2)
                .simultaneousGesture(TapGesture().onEnded { openDetailsIfFailed() })
            VStack(alignment: .leading, spacing: 3) {
                // A click on the icon, name or status of a row with an error opens its details (review N3-14);
                // the round buttons and attention actions keep their own clicks.
                Text(TransferPresentation.name(job))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .simultaneousGesture(TapGesture().onEnded { openDetailsIfFailed() })
                if showsProgress {
                    if job.state == .preparing || (job.state == .queued && job.totalItems == 0) {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                    } else {
                        ProgressView(value: job.fractionCompleted).progressViewStyle(.linear).controlSize(.small)
                            .tint(job.state == .running ? Color.accentColor : Color.secondary)
                    }
                }
                Text(statusLine(status.text))
                    .font(.caption)
                    .foregroundStyle(status.tone.color)
                    .lineLimit(compact ? 2 : 3)
                    .fixedSize(horizontal: false, vertical: true)
                    .onTapGesture { openDetailsIfFailed() }
                    .popover(isPresented: $showDetails, arrowEdge: .bottom) { JobErrorDetails(job: job) }
                if !compact, let note = job.note {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
                JobAttentionActions(job: job, showDetails: $showDetails)
            }
            Spacer(minLength: 4)
            JobRoundButtons(job: job)
        }
        .contentShape(Rectangle())
        .contextMenu { JobContextMenu(job: job) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(TransferPresentation.name(job)), \(status.text)")
    }

    private func openDetailsIfFailed() {
        if job.error != nil || job.underlyingError != nil { showDetails = true }
    }

    private var showsProgress: Bool {
        !job.state.isFinished && job.state != .needsSignIn
    }

    /// In the window the route goes first (“To acme/web — part 91 of 148 — 1.43 GB of 2.31 GB — 18.2 MB/s”).
    private func statusLine(_ text: String) -> String {
        guard !compact, !job.state.isFinished else { return text }
        var parts = [TransferPresentation.route(job, accountName: accountName)]
        if job.state == .running, let item = singleItem, let completed = item.completedParts, let total = item.totalParts {
            parts.append(String(localized: "part \(min(total, completed + 1)) of \(total)"))
        }
        parts.append(text)
        if case .upload(let spec) = job.spec, let options = UploadOptions(spec.options).summary { parts.append(options) }
        return parts.joined(separator: " — ")
    }

    private var accountName: String? {
        guard AppModel.shared.accounts.count > 1, let id = UUID(uuidString: job.accountID) else { return nil }
        return AppModel.shared.account(id)?.name
    }
}

private struct JobIcon: View {
    let job: TransferJobSnapshot

    var body: some View {
        let (symbol, color): (String, Color) = {
            switch job.state {
            case .failed: return ("exclamationmark.circle.fill", .red)
            case .needsAccess, .needsSignIn: return ("exclamationmark.triangle.fill", .orange)
            case .paused where job.pauseReason == .encryptionRejected: return ("exclamationmark.triangle.fill", .orange)
            case .completed where job.failedItems > 0 || job.itemsWithChangedLocalFile > 0: return ("exclamationmark.triangle.fill", .orange)
            case .paused, .interrupted: return ("pause.circle", .secondary)
            case .cancelled: return ("xmark.circle", .secondary)
            case .completed: return (TransferPresentation.symbol(job), .secondary)
            default: return (TransferPresentation.symbol(job), .accentColor)
            }
        }()
        Image(systemName: symbol)
            .font(.title2)
            .foregroundStyle(color)
            .frame(width: 24)
            .accessibilityHidden(true)
    }
}

/// Round buttons (Safari style): pause / resume, stop, reveal, retry.
private struct JobRoundButtons: View {
    let job: TransferJobSnapshot
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let service = AppModel.shared.transfers
        HStack(spacing: 6) {
            switch job.state {
            case .queued, .preparing, .running:
                round("pause.circle.fill", String(localized: "Pause")) { service.pause(job.id) }
                round("xmark.circle.fill", String(localized: "Stop")) { service.cancel(job.id) }
            case .paused, .interrupted:
                round("play.circle.fill", String(localized: "Resume")) { service.resume(job.id) }
                round("xmark.circle.fill", String(localized: "Stop")) { service.cancel(job.id) }
            case .needsAccess, .needsSignIn:
                round("xmark.circle.fill", String(localized: "Stop")) { service.cancel(job.id) }
            case .failed:
                round("arrow.clockwise.circle.fill", String(localized: "Retry")) { service.retryFailed(job.id) }
            case .completed:
                if job.failedItems > 0 {
                    round("arrow.clockwise.circle.fill", String(localized: "Retry Failed")) { service.retryFailed(job.id) }
                }
                if JobReveal.canReveal(job) {
                    round("magnifyingglass.circle.fill", JobReveal.title(job)) { JobReveal.reveal(job, openWindow: openWindow) }
                }
            case .cancelled:
                EmptyView()
            }
        }
        .padding(.top, 2)
    }

    private func round(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title2)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Buttons for states that need a decision (spec 6.7, 6.8).
private struct JobAttentionActions: View {
    let job: TransferJobSnapshot
    @Binding var showDetails: Bool
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let service = AppModel.shared.transfers
        let buttons = HStack(spacing: 8) {
            switch job.state {
            case .needsAccess:
                if case .download = job.spec {
                    Button("Grant Access…") { relocate(chooseAnother: false) }
                    Button("Choose Another Folder…") { relocate(chooseAnother: true) }
                } else {
                    Button("Locate…") { relocate(chooseAnother: false) }
                }
            case .needsSignIn:
                Button("Sign In Again") {
                    AppModel.shared.settingsTab = .accounts
                    AppModel.shared.settingsAccountSelection = UUID(uuidString: job.accountID)
                    openSettings()
                }
                Button("Retry") { service.retrySignIn(accountID: job.accountID) }
            case .paused where job.pauseReason == .encryptionRejected:
                Button("Change Options…") { changeOptions() }
                Button("Retry") { service.resume(job.id) }
                Button("Show Details") { showDetails = true }
            case .failed:
                if job.error != nil { Button("Show Details") { showDetails = true } }
            default:
                if job.itemsWithChangedLocalFile > 0 {
                    Button("Start Over") { service.startOver(job.id) }
                }
            }
        }
        .buttonStyle(.link)
        .font(.caption)
        buttons
    }

    private func relocate(chooseAnother: Bool) {
        let window = NSApp.keyWindow
        Task { await AppModel.shared.transfers.relocate(job, chooseAnother: chooseAnother, window: window) }
    }

    private func changeOptions() {
        guard case .upload(let spec) = job.spec, let accountID = UUID(uuidString: job.accountID) else { return }
        let box = OptionsBox(options: UploadOptions(spec.options))
        Task {
            let ok = await SheetHost.present { finish in
                ChangeOptionsSheet(box: box, accountID: accountID, bucket: spec.bucket, finish: finish)
            }
            if ok { AppModel.shared.transfers.changeOptions(job, to: box.options) }
        }
    }
}

@MainActor @Observable
final class OptionsBox {
    var options: UploadOptions
    init(options: UploadOptions) { self.options = options }
}

/// “Change Options…” for an upload the server rejected (spec 6.7).
private struct ChangeOptionsSheet: View {
    @Bindable var box: OptionsBox
    let accountID: UUID
    let bucket: String
    let finish: @MainActor (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Change Upload Options").font(.headline)
            Text("The server rejected the encryption settings. Choose different ones; the upload continues with the remaining files.")
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.secondary)
            Form {
                UploadOptionsForm(options: $box.options,
                                  seenClasses: AppModel.shared.session(accountID)?.seenStorageClasses ?? [],
                                  recentKeys: UploadDefaults.recentKMSKeys(accountID: accountID))
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { finish(false) }.keyboardShortcut(.cancelAction)
                Button("Continue Upload") { finish(true) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

/// Error popover: human sentence, code, request ID, Copy Details (spec 6.3).
struct JobErrorDetails: View {
    let job: TransferJobSnapshot

    var body: some View {
        let info = job.error
        VStack(alignment: .leading, spacing: 8) {
            Text(TransferPresentation.errorLine(info, job: job)).font(.headline).fixedSize(horizontal: false, vertical: true)
            ErrorDetailsView(details: Self.details(info, underlying: job.underlyingError))
        }
        .padding()
        .frame(width: 380)
    }

    static func details(_ info: TransferErrorInfo?, underlying: (any Error)?) -> String {
        guard let info else { return underlying.map { "\($0)" } ?? "" }
        var lines: [String] = []
        if let operation = info.operation, !operation.isEmpty {
            lines.append("\(operation)" + (info.statusCode.map { " → HTTP \($0)" } ?? ""))
        }
        if let code = info.code { lines.append("Code: \(code)") }
        lines.append("Message: \(info.message)")
        if let requestID = info.requestID { lines.append("RequestId: \(requestID)") }
        if let raw = info.rawBody, !raw.isEmpty, raw.count < 4000 { lines.append("\n\(raw)") }
        return lines.joined(separator: "\n")
    }
}

/// Context menu (spec 6.3): Pause/Resume, Stop, Retry, Show in Finder, Show in Bucket, Copy S3 URI, Remove from List.
struct JobContextMenu: View {
    let job: TransferJobSnapshot
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let service = AppModel.shared.transfers
        if [.queued, .preparing, .running].contains(job.state) {
            Button("Pause") { service.pause(job.id) }
        } else if [.paused, .interrupted, .needsAccess, .needsSignIn].contains(job.state) {
            Button("Resume") { service.resume(job.id) }
        }
        Button("Stop") { service.cancel(job.id) }.disabled(job.state.isFinished)
        Button("Retry") { service.retryFailed(job.id) }
            .disabled(!(job.state == .failed || (job.state == .completed && job.failedItems > 0)))
        Divider()
        Button("Show in Finder") { JobReveal.revealInFinder(job) }.disabled(!JobReveal.hasLocalSide(job))
        Button("Show in Bucket") { JobReveal.showInBucket(job, openWindow: openWindow) }
        Button("Copy S3 URI") { JobReveal.copyS3URI(job) }
        Divider()
        Button("Remove from List") { service.remove(job.id) }
    }
}

// MARK: - Reveal

@MainActor
enum JobReveal {
    static func hasLocalSide(_ job: TransferJobSnapshot) -> Bool {
        switch job.spec {
        case .upload, .download: true
        default: false
        }
    }

    static func canReveal(_ job: TransferJobSnapshot) -> Bool {
        job.state == .completed && job.completedItems > 0 && job.kind != .delete
    }

    static func title(_ job: TransferJobSnapshot) -> String {
        if case .download = job.spec { return String(localized: "Show in Finder") }
        return String(localized: "Show in Bucket")
    }

    static func reveal(_ job: TransferJobSnapshot, openWindow: OpenWindowAction) {
        if case .download = job.spec { revealInFinder(job) } else { showInBucket(job, openWindow: openWindow) }
    }

    static func revealInFinder(_ job: TransferJobSnapshot) {
        switch job.spec {
        case .download(let spec):
            guard let grant = try? LocalBookmarks.resolve(spec.destination, purpose: .writeDestination) else { return }
            defer { grant.release() }
            if spec.entries.count == 1 {
                let name = RemotePaths.lastComponent(of: spec.entries[0].key).nilIfEmpty ?? spec.bucket
                let url = grant.url.appending(path: name)
                if FileManager.default.fileExists(atPath: url.path) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                    return
                }
            }
            NSWorkspace.shared.activateFileViewerSelecting([grant.url])
        case .upload(let spec):
            let urls = spec.sources.compactMap { try? LocalBookmarks.resolve($0, purpose: .readSource) }
            NSWorkspace.shared.activateFileViewerSelecting(urls.map(\.url))
            for grant in urls { grant.release() }
        default:
            break
        }
    }

    /// The bucket location a job writes to (or reads from).
    static func location(_ job: TransferJobSnapshot) -> (Location, select: String?)? {
        guard let accountID = UUID(uuidString: job.accountID) else { return nil }
        switch job.spec {
        case .upload(let spec):
            let select = spec.sources.count == 1 ? spec.sources[0].url.lastPathComponent : nil
            return (Location(accountID: accountID, bucket: spec.bucket, prefix: spec.prefix), select)
        case .download(let spec):
            let first = spec.entries.first
            return (Location(accountID: accountID, bucket: spec.bucket, prefix: first.map { RemotePaths.parent(of: $0.key) } ?? ""),
                    first.map { RemotePaths.lastComponent(of: $0.key) })
        case .copy(let spec):
            let first = spec.entries.first
            return (Location(accountID: accountID, bucket: spec.destinationBucket,
                             prefix: first.map { RemotePaths.parent(of: $0.destination) } ?? ""),
                    first.map { RemotePaths.lastComponent(of: $0.destination) })
        case .delete(let spec):
            return (Location(accountID: accountID, bucket: spec.bucket,
                             prefix: spec.entries.first.map { RemotePaths.parent(of: $0.key) } ?? ""), nil)
        }
    }

    static func showInBucket(_ job: TransferJobSnapshot, openWindow: OpenWindowAction) {
        guard let (location, name) = location(job) else { return }
        if let browser = TransferWindows.frontBrowser {
            browser.navigate(to: location)
            if let name {
                let prefix = location.prefix
                Task {
                    try? await Task.sleep(for: .milliseconds(600))
                    if let row = browser.rows.first(where: { $0.name == name && PathParser.parent(of: $0.key) == prefix || $0.key == prefix + name }) {
                        browser.selection = [row.id]
                    }
                }
            }
            browser.window?.makeKeyAndOrderFront(nil)
        } else {
            openWindow(value: WindowValue(location: location))
        }
    }

    static func copyS3URI(_ job: TransferJobSnapshot) {
        guard let (location, name) = location(job) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("s3://\(location.bucket)/\(location.prefix)\(name ?? "")", forType: .string)
    }
}

// MARK: - Main window status bar note

/// “3 transfers were interrupted — Resume All” in the main window's status bar (spec 6.8).
struct InterruptedTransfersNote: View {
    var body: some View {
        let count = AppModel.shared.transfers.summary.interruptedCount
        if count > 0 {
            HStack(spacing: 4) {
                Image(systemName: "pause.circle").foregroundStyle(.orange)
                Text(count == 1 ? String(localized: "1 transfer was interrupted —") : String(localized: "\(count) transfers were interrupted —"))
                    .foregroundStyle(.secondary)
                Button("Resume All") { AppModel.shared.transfers.resumeAll() }
                    .buttonStyle(.link)
            }
            .font(.callout)
        }
    }
}
