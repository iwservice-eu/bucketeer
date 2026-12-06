import Foundation

/// The persisted form of a job (one JSON file per job: `<directory>/<job UUID>.json`).
struct TransferJobRecord: Sendable, Codable {
    static let currentVersion = 1

    var version = TransferJobRecord.currentVersion
    /// Increases with every change; the journal never overwrites a newer revision with an older one.
    var revision: Int = 0
    var id: UUID
    var kind: TransferJobKind
    var accountID: String
    var title: String
    var spec: TransferJobSpec
    var state: TransferJobState
    var pauseReason: TransferPauseReason?
    var createdAt: Date
    var startedAt: Date?
    var finishedAt: Date?
    /// Items have been listed / enumerated (otherwise expansion runs again on resume).
    var expanded: Bool
    var largeOperationConfirmed: Bool
    var conflictPolicy: ConflictPolicy?
    /// “Apply to all” answer given for this job.
    var conflictApplyToAll: ConflictResolution?
    var items: [TransferItem]
    var error: TransferErrorInfo?
    var note: String?
}

/// Writes job records off the engine actor. Saves are coalesced per job; the newest revision wins.
actor TransferJournal {
    let directory: URL?
    private var pending: [UUID: TransferJobRecord] = [:]
    private var written: [UUID: Int] = [:]
    private var removed: Set<UUID> = []
    private var flushScheduled = false
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    init(directory: URL?) {
        self.directory = directory
    }

    /// Queues a save. `immediately` writes before returning (e.g. right after an UploadId was created).
    func save(_ record: TransferJobRecord, immediately: Bool = false) {
        guard directory != nil, !removed.contains(record.id) else { return }
        if let existing = pending[record.id], existing.revision > record.revision { return }
        if let done = written[record.id], done > record.revision { return }
        pending[record.id] = record
        if immediately {
            write(record.id)
        } else if !flushScheduled {
            flushScheduled = true
            Task {
                try? await Task.sleep(nanoseconds: 500_000_000)
                self.flushAll()
            }
        }
    }

    func flushAll() {
        flushScheduled = false
        for id in Array(pending.keys) { write(id) }
    }

    func remove(_ id: UUID) {
        pending[id] = nil
        removed.insert(id)
        guard let url = fileURL(id) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func write(_ id: UUID) {
        guard let record = pending.removeValue(forKey: id), let url = fileURL(id) else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(record)
            try data.write(to: url, options: .atomic)
            written[id] = record.revision
        } catch {
            // Journal failures must never break transfers; the next save retries.
        }
    }

    private func fileURL(_ id: UUID) -> URL? {
        directory?.appendingPathComponent("\(id.uuidString).json")
    }

    /// Reads every job record in the directory (unreadable files are skipped).
    nonisolated static func loadAll(from directory: URL) -> [TransferJobRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  let record = try? decoder.decode(TransferJobRecord.self, from: data),
                  record.version <= TransferJobRecord.currentVersion else { return nil }
            return record
        }
    }
}
