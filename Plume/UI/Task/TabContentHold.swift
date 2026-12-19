import Foundation
import Observation

/// The tabs a task's content keeps showing for the frame that changes its
/// tab selection, so that frame moves the strip and starts the switch
/// transition without building the incoming tab.
@MainActor
@Observable
final class TabContentHold {
    static let shared = TabContentHold()

    private var held: [UUID: [UUID]] = [:]
    @ObservationIgnored private var generation = 0

    func shown(for taskID: UUID) -> [UUID]? { held[taskID] }

    /// Releases once the current turn's frame has committed.
    func hold(_ shown: [UUID], for taskID: UUID) {
        held[taskID] = shown
        generation += 1
        let token = generation
        AfterCommit.perform { [weak self] in
            guard let self, self.generation == token else { return }
            self.held = [:]
        }
    }
}
