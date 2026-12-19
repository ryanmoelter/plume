import SwiftUI

/// Keeps `ReviewQueueStore` tracking the projects of `tasks` and the
/// configured ones, and polling, while the view is on screen.
private struct ReviewQueueTracking: ViewModifier {
    let tasks: [WorkTask]
    @State private var store = ReviewQueueStore.shared
    @State private var settings = AppSettings.shared

    private struct Inputs: Equatable {
        let isEnabled: Bool
        let repoPaths: [String]
        let configuration: ProjectsConfiguration
    }

    func body(content: Content) -> some View {
        let inputs = Inputs(
            isEnabled: store.isLabEnabled,
            repoPaths: Array(Set(tasks.flatMap(\.tabRepositories))).sorted(),
            configuration: settings.projectsConfiguration
        )
        // A changed input cancels the running loop, so turning the lab off
        // stops the polling.
        content.task(id: inputs) {
            guard inputs.isEnabled else { return }
            await store.track(repoPaths: inputs.repoPaths, configuration: inputs.configuration)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(ReviewQueueStore.pollInterval))
                guard !Task.isCancelled else { return }
                store.refreshIfDue()
            }
        }
    }
}

extension View {
    func reviewQueueTracking(tasks: [WorkTask]) -> some View {
        modifier(ReviewQueueTracking(tasks: tasks))
    }
}
