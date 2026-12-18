import Foundation
import Observation

/// When each task was last opened, for Home's ordering of idle agents.
///
/// A task switch records the time here, and `WorkTask.lastOpenedAt` gets it
/// only once selection has been still for `writeDelay`. Writing the model
/// during the switch has every query over tasks refetch and the sidebar
/// re-evaluate in the switch's own frame.
@MainActor
@Observable
final class TaskOpenStamps {
    static let shared = TaskOpenStamps()

    private(set) var pending: [UUID: Date] = [:]
    @ObservationIgnored private let writeDelay: Duration
    @ObservationIgnored private var write: ((UUID, Date) -> Void)?
    @ObservationIgnored private var pendingWrite: Task<Void, Never>?

    init(writeDelay: Duration = .seconds(2)) {
        self.writeDelay = writeDelay
    }

    func lastOpened(_ task: WorkTask) -> Date? {
        pending[task.id] ?? task.lastOpenedAt
    }

    /// `write` stores one stamp; the latest call's closure writes them all.
    func record(_ taskIDs: [UUID], at date: Date = Date(), write: @escaping (UUID, Date) -> Void) {
        guard !taskIDs.isEmpty else { return }
        for id in taskIDs { pending[id] = date }
        self.write = write
        pendingWrite?.cancel()
        pendingWrite = Task { [weak self, writeDelay] in
            try? await Task.sleep(for: writeDelay)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    func flush() {
        pendingWrite?.cancel()
        pendingWrite = nil
        guard !pending.isEmpty, let write else { return }
        let stamps = pending
        pending = [:]
        for (id, date) in stamps { write(id, date) }
    }
}
