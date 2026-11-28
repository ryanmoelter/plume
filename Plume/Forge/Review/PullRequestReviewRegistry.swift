import Foundation
import Observation

/// One `PullRequestReviewing` per pull request, shared by every tab that
/// shows it and kept for the app's lifetime.
@MainActor
final class PullRequestReviewRegistry {
    static let shared = PullRequestReviewRegistry()

    /// Builds the reviewing for a pull request the registry has not seen.
    /// `directory` is the task folder, a checkout of the repository when the
    /// task has one.
    static var makeReviewing: @MainActor (PullRequestReference, _ directory: String?) -> any PullRequestReviewing = { reference, directory in
        #if DEBUG
        if ProcessInfo.processInfo.environment[fixtureEnvironmentKey] == "1" {
            return FixturePullRequestReviewing(detail: .fixture(reference: reference))
        }
        #endif
        let store = PullRequestDetailStore(reference: reference, directory: directory)
        Task { await store.refresh() }
        return store
    }

    #if DEBUG
    /// Set to `1` to serve every pull request from the in-memory fixture, for
    /// driving the UI offline.
    static let fixtureEnvironmentKey = "PLUME_PR_FIXTURE"
    #endif

    private var reviewings: [PullRequestReference: any PullRequestReviewing] = [:]

    func reviewing(for reference: PullRequestReference, directory: String?) -> any PullRequestReviewing {
        if let existing = reviewings[reference] {
            if let directory, let store = existing as? PullRequestDetailStore { store.useDirectory(directory) }
            return existing
        }
        let made = Self.makeReviewing(reference, directory)
        reviewings[reference] = made
        if let detail = made.detail { PullRequestTabTitles.shared.record(detail) }
        return made
    }
}

/// Pull request titles for tab chips, recorded by whatever loads a
/// `PullRequestDetail`.
@MainActor
@Observable
final class PullRequestTabTitles {
    static let shared = PullRequestTabTitles()

    private var titles: [PullRequestReference: String] = [:]

    func title(for reference: PullRequestReference) -> String? {
        titles[reference]
    }

    func record(_ detail: PullRequestDetail) {
        guard titles[detail.reference] != detail.title else { return }
        titles[detail.reference] = detail.title
    }
}
