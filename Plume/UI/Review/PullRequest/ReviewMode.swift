import Foundation
import Observation

/// What a pull request review tab shows.
enum ReviewMode: String, CaseIterable, Hashable, Sendable {
    case overview
    case files

    var title: String {
        switch self {
        case .overview: "Overview"
        case .files: "Files"
        }
    }
}

/// Each pull request tab's mode, in memory, so it survives the tab
/// unmounting on a task switch.
@MainActor
@Observable
final class ReviewModeStore {
    static let shared = ReviewModeStore()

    private var modes: [UUID: ReviewMode] = [:]

    func mode(for tabID: UUID) -> ReviewMode {
        modes[tabID] ?? .overview
    }

    func setMode(_ mode: ReviewMode, for tabID: UUID) {
        modes[tabID] = mode
    }
}

/// The thread a pull request tab's Files view should reveal, set when the
/// Overview jumps to it and cleared by the Files view once it has scrolled.
@MainActor
@Observable
final class PullRequestFilesFocus {
    static let shared = PullRequestFilesFocus()

    private var pending: [UUID: String] = [:]

    func pendingThreadID(for tabID: UUID) -> String? { pending[tabID] }

    func setPendingThread(_ id: String?, for tabID: UUID) { pending[tabID] = id }
}
