import Foundation
import Observation

/// Each tab's plan panel state, held in memory so it survives the chat view
/// being unmounted by a tab or task switch. A tab with no entry is closed.
@MainActor
@Observable
final class PlanPresentationStore {
    static let shared = PlanPresentationStore()

    private var byTab: [UUID: PlanPresentation] = [:]

    func presentation(for tabID: UUID) -> PlanPresentation {
        byTab[tabID] ?? .hidden(.closed)
    }

    func set(_ presentation: PlanPresentation, for tabID: UUID) {
        guard self.presentation(for: tabID) != presentation else { return }
        byTab[tabID] = presentation
    }

    func forget(tabID: UUID) {
        byTab.removeValue(forKey: tabID)
    }
}
