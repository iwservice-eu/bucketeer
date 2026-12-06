import Foundation
import Observation

/// Main-actor model for SwiftUI: mirrors the engine's snapshot stream (toolbar ring, popover, Transfers window).
@MainActor
@Observable
public final class TransferMonitor {
    public private(set) var snapshot: TransferSnapshot = .empty
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(engine: TransferEngine) {
        task = Task { [weak self] in
            let stream = await engine.snapshots()
            for await snapshot in stream {
                self?.snapshot = snapshot
            }
        }
    }

    public var jobs: [TransferJobSnapshot] { snapshot.jobs }
    public var activeJobs: [TransferJobSnapshot] { snapshot.jobs.filter { $0.state.isActive } }
    public var isTransferring: Bool { snapshot.activeJobs > 0 }
    public var fractionCompleted: Double { snapshot.fractionCompleted }

    public func stop() {
        task?.cancel()
        task = nil
    }
}
