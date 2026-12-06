import AppKit
import BucketeerCore
import BucketeerTransfer
import SwiftUI

enum TransfersFilter: String, CaseIterable, Identifiable {
    case all, active, failed, done
    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: String(localized: "All")
        case .active: String(localized: "Active")
        case .failed: String(localized: "Failed")
        case .done: String(localized: "Done")
        }
    }

    func includes(_ job: TransferJobSnapshot) -> Bool {
        switch self {
        case .all: true
        case .active: !job.state.isFinished
        case .failed: job.state == .failed || job.failedItems > 0 || EngineTransferService.needsAttention(job)
        case .done: job.state == .completed || job.state == .cancelled
        }
    }
}

/// Expanded jobs and their lazily loaded items.
@MainActor @Observable
final class TransfersWindowModel {
    var filter: TransfersFilter = .all
    var expanded: Set<UUID> = []
    var selection: Set<String> = []
    private(set) var items: [UUID: [TransferItemSnapshot]] = [:]
    /// How many items of an expanded job are shown (virtualised list, “Show More”).
    var limits: [UUID: Int] = [:]

    /// Refreshes items of expanded jobs and of active single-file jobs (part counts).
    func refresh(jobs: [TransferJobSnapshot]) async {
        let service = AppModel.shared.transfers
        var wanted = Set(expanded)
        for job in jobs where job.totalItems == 1 && !job.state.isFinished { wanted.insert(job.id) }
        for id in wanted {
            guard let job = jobs.first(where: { $0.id == id }) else { continue }
            if items[id] != nil, job.state.isFinished || job.state == .paused || job.state == .interrupted, items[id]?.count == job.totalItems {
                continue
            }
            items[id] = await service.items(of: id)
        }
        for id in items.keys where !wanted.contains(id) { items[id] = nil }
    }

    func toggle(_ id: UUID) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }
}

/// The Transfers window (⌥⌘L, spec 6.5): filter, expandable jobs with per-item rows, footer.
struct TransfersWindow: View {
    static let id = "transfers"
    @State private var model = TransfersWindowModel()
    @Environment(\.openSettings) private var openSettings

    private enum Row: Identifiable {
        case job(TransferJobSnapshot)
        case item(TransferItemSnapshot, TransferJobSnapshot)
        case more(TransferJobSnapshot, remaining: Int)
        case note(String, TransferJobSnapshot)

        var id: String {
            switch self {
            case .job(let job): "j:\(job.id)"
            case .item(let item, _): "i:\(item.id)"
            case .more(let job, _): "m:\(job.id)"
            case .note(_, let job): "n:\(job.id)"
            }
        }
    }

    var body: some View {
        let service = AppModel.shared.transfers
        let jobs = service.jobs.reversed().filter(model.filter.includes)
        VStack(spacing: 0) {
            TransfersBanner(onReview: { model.filter = .active })
            if jobs.isEmpty {
                ContentUnavailableView(emptyTitle, systemImage: "arrow.up.arrow.down",
                                       description: Text(model.filter == .all ? "Uploads, downloads and long operations appear here." : ""))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $model.selection) {
                    ForEach(rows(for: Array(jobs))) { row in
                        rowView(row).tag(row.id)
                    }
                }
                .listStyle(.inset)
                .alternatingRowBackgrounds(.disabled)
                // Keyboard (review N3-14): Space pauses / resumes, → / ← expand / collapse, ⌘. stops.
                .onKeyPress(.space) { selectedJobs.isEmpty ? .ignored : { togglePause(); return .handled }() }
                .onKeyPress(.rightArrow) { setExpanded(true) }
                .onKeyPress(.leftArrow) { setExpanded(false) }
                .background {
                    Button("Stop") { stopSelected() }
                        .keyboardShortcut(".", modifiers: .command)
                        .opacity(0)
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                        .disabled(selectedJobs.isEmpty)
                }
            }
            Divider()
            footer
        }
        // Wide enough for title + filter + Pause All + More without the toolbar truncating the subtitle.
        .frame(minWidth: 640, minHeight: 320)
        .navigationTitle("Transfers")
        .navigationSubtitle(subtitle)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Show", selection: $model.filter) {
                    ForEach(TransfersFilter.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            ToolbarItem(placement: .primaryAction) {
                PauseResumeAllButton()
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Retry All Failed") { service.retryAllFailed() }
                        .disabled(!service.jobs.contains { $0.state == .failed || $0.failedItems > 0 })
                    Button("Clear Completed") { service.clearFinished() }
                        .disabled(!service.jobs.contains { $0.state.isFinished })
                    Divider()
                    Button("Transfer Settings…") { showTransferSettings() }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
                .help("More")
            }
        }
        .task(id: refreshKey(Array(jobs))) {
            while !Task.isCancelled {
                await model.refresh(jobs: AppModel.shared.transfers.jobs)
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onDeleteCommand {
            for id in model.selection where id.hasPrefix("j:") {
                if let uuid = UUID(uuidString: String(id.dropFirst(2))) { service.remove(uuid) }
            }
        }
    }

    private var selectedJobs: [TransferJobSnapshot] {
        let ids = Set(model.selection.compactMap { $0.hasPrefix("j:") ? UUID(uuidString: String($0.dropFirst(2))) : nil })
        return AppModel.shared.transfers.jobs.filter { ids.contains($0.id) }
    }

    private func togglePause() {
        let service = AppModel.shared.transfers
        for job in selectedJobs {
            switch job.state {
            case .queued, .preparing, .running: service.pause(job.id)
            case .paused, .interrupted: service.resume(job.id)
            default: break
            }
        }
    }

    private func stopSelected() {
        for job in selectedJobs where !job.state.isFinished { AppModel.shared.transfers.cancel(job.id) }
    }

    private func setExpanded(_ expand: Bool) -> KeyPress.Result {
        let jobs = selectedJobs.filter { $0.totalItems > 1 }
        guard !jobs.isEmpty else { return .ignored }
        for job in jobs {
            if expand { model.expanded.insert(job.id) } else { model.expanded.remove(job.id) }
        }
        return .handled
    }

    private var emptyTitle: String {
        switch model.filter {
        case .all: String(localized: "No Transfers")
        case .active: String(localized: "Nothing Is Transferring")
        case .failed: String(localized: "No Failed Transfers")
        case .done: String(localized: "No Finished Transfers")
        }
    }

    private func refreshKey(_ jobs: [TransferJobSnapshot]) -> String {
        "\(model.expanded.sorted { $0.uuidString < $1.uuidString })-\(jobs.filter { !$0.state.isFinished }.count)"
    }

    private func rows(for jobs: [TransferJobSnapshot]) -> [Row] {
        var rows: [Row] = []
        for job in jobs {
            rows.append(.job(job))
            guard model.expanded.contains(job.id), let items = model.items[job.id] else { continue }
            if let note = TransferPresentation.archivedNote(items) { rows.append(.note(note, job)) }
            let limit = model.limits[job.id] ?? 500
            rows += items.prefix(limit).map { .item($0, job) }
            if items.count > limit { rows.append(.more(job, remaining: items.count - limit)) }
        }
        return rows
    }

    @ViewBuilder private func rowView(_ row: Row) -> some View {
        switch row {
        case .job(let job):
            HStack(alignment: .top, spacing: 4) {
                if job.totalItems > 1 {
                    Button { model.toggle(job.id) } label: {
                        Image(systemName: "chevron.right")
                            .rotationEffect(.degrees(model.expanded.contains(job.id) ? 90 : 0))
                            .foregroundStyle(.secondary)
                            .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 6)
                    .accessibilityLabel(model.expanded.contains(job.id) ? "Collapse" : "Expand")
                } else {
                    Color.clear.frame(width: 14, height: 14)
                }
                TransferJobRow(job: job, compact: false,
                               singleItem: job.totalItems == 1 ? model.items[job.id]?.first : nil)
            }
            .padding(.vertical, 4)
        case .item(let item, let job):
            TransferItemRow(item: item, job: job)
                .padding(.leading, 44)
        case .more(let job, let remaining):
            Button(String(localized: "Show \(Format.count(min(remaining, 500))) More")) {
                model.limits[job.id, default: 500] += 500
            }
            .buttonStyle(.link)
            .padding(.leading, 44)
        case .note(let text, _):
            Text(text).font(.caption).foregroundStyle(.secondary).padding(.leading, 44)
        }
    }

    private var subtitle: String {
        let service = AppModel.shared.transfers
        let jobs = service.jobs
        let summary = service.summary
        let failed = summary.failedCount
        // Kept short so it fits next to the centred filter (the speed is on each row and in the popover).
        if summary.activeCount > 0 {
            var text = String(localized: "\(summary.activeCount) active")
            if failed > 0 { text += ", " + String(localized: "\(failed) failed") }
            return text
        }
        let paused = jobs.filter { $0.state == .paused || $0.state == .interrupted }.count
        if paused > 0 { return String(localized: "\(paused) paused") }
        if failed > 0 { return String(localized: "\(failed) failed") }
        return jobs.isEmpty ? "" : String(localized: "Nothing is transferring")
    }

    private var footer: some View {
        let service = AppModel.shared.transfers
        let config = TransferSettingsMapping.configuration()
        let files = config.maxConcurrentFiles == 1 ? String(localized: "1 file at a time") : String(localized: "\(config.maxConcurrentFiles) files at a time")
        let limit: String = {
            switch (config.uploadSpeedLimit, config.downloadSpeedLimit) {
            case (nil, nil): return String(localized: "no speed limit")
            case (let up?, nil): return String(localized: "uploads limited to \(Format.size(up))/s")
            case (nil, let down?): return String(localized: "downloads limited to \(Format.size(down))/s")
            case (let up?, let down?): return String(localized: "limited to \(Format.size(up))/s up, \(Format.size(down))/s down")
            }
        }()
        let history: String = switch config.historyRetention {
        case nil: String(localized: "History is kept until you clear it")
        case let value? where value > 2 * 24 * 3600: String(localized: "History is kept for one week")
        default: String(localized: "History is kept for one day")
        }
        return HStack(spacing: 12) {
            Button("\(files) · \(limit)") { showTransferSettings() }
                .buttonStyle(.link)
                .lineLimit(1)
                .fixedSize()
                .help("Transfer Settings…")
            // Shown only when it fits whole (no “History is k…”).
            ViewThatFits(in: .horizontal) {
                Text(history).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                Color.clear.frame(width: 0, height: 0)
            }
            .layoutPriority(-1)
            Spacer()
            Button("Clear Completed") { service.clearFinished() }
                .disabled(!service.jobs.contains { $0.state.isFinished })
                .fixedSize()
            Button("Retry All Failed") { service.retryAllFailed() }
                .disabled(!service.jobs.contains { $0.state == .failed || $0.failedItems > 0 })
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func showTransferSettings() {
        AppModel.shared.settingsTab = .transfers
        openSettings()
    }
}

/// One file of an expanded job (spec 6.2: failed first, then active, then the rest).
private struct TransferItemRow: View {
    let item: TransferItemSnapshot
    let job: TransferJobSnapshot
    @State private var showDetails = false

    var body: some View {
        let status = TransferPresentation.itemStatus(item, job: job)
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(status.tone == .normal ? Color.secondary : status.tone.color)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.item.displayName).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(status.text).font(.caption).foregroundStyle(status.tone.color).lineLimit(1)
                    if item.item.error != nil {
                        Button("Show Details") { showDetails = true }
                            .buttonStyle(.link)
                            .font(.caption)
                            .popover(isPresented: $showDetails, arrowEdge: .bottom) {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(TransferPresentation.errorLine(item.item.error, job: job)).font(.headline)
                                    ErrorDetailsView(details: JobErrorDetails.details(item.item.error, underlying: nil))
                                }
                                .padding()
                                .frame(width: 380)
                            }
                    }
                    if item.item.state == .needsAccess, case .upload = job.spec {
                        Button("Locate…") {
                            let window = NSApp.keyWindow
                            Task {
                                await AppModel.shared.transfers.relocate(job, sourceIndex: item.item.sourceRootIndex,
                                                                         chooseAnother: false, window: window)
                            }
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                    if item.item.state == .localFileChanged {
                        Button("Start Over") { Task { await AppModel.shared.transfers.engine.startOver(job.id, itemIDs: [item.id]) } }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                }
            }
            Spacer()
            if item.item.state == .running, item.item.totalBytes > 0 {
                ProgressView(value: Double(item.item.transferredBytes), total: Double(item.item.totalBytes))
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .frame(width: 80)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var icon: String {
        switch item.item.state {
        case .completed: "checkmark.circle"
        case .running: "arrow.triangle.2.circlepath"
        case .failed: "exclamationmark.circle.fill"
        case .needsAccess, .localFileChanged: "exclamationmark.triangle.fill"
        case .skipped: "arrow.uturn.right.circle"
        case .cancelled: "xmark.circle"
        case .queued: "circle.dotted"
        }
    }
}
