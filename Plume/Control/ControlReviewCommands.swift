#if DEBUG
import Foundation
import SwiftData

/// `taskID` is a task's ID or a substring of its title; without it, the
/// frontmost window's selected task.
nonisolated struct ReviewOpenParams: Decodable, Equatable {
    var taskID: String?
}

/// `review.open`: the Tab menu's New Review Tab needs an active scene, which a
/// driven instance never has.
@MainActor
enum ControlReviewCommands {
    static func open(_ params: ReviewOpenParams) throws -> TabTaskResult {
        guard AppSettings.shared.labsReviewEnabled else {
            throw ControlError.badParams("review tabs are a Labs feature; turn them on in Settings ▸ Labs, or launch with PLUME_LABS_REVIEW=1")
        }
        guard let window = CLICommandHandler.shared.frontmostWindow else { throw ControlError.noWindow }
        return try open(params, selected: window.selectedTaskID().flatMap(window.task), in: window.context)
    }

    static func open(_ params: ReviewOpenParams, selected: WorkTask?, in context: ModelContext) throws -> TabTaskResult {
        let task: WorkTask
        if let name = params.taskID {
            task = try ControlTabCommands.task(name, among: try ControlTabCommands.liveTasks(in: context))
        } else {
            guard let selected else { throw ControlError.notFound("a selected task") }
            task = selected
        }
        guard !task.isSurface else { throw ControlError.badParams("that task takes no local review") }
        let tab = ReviewNavigation.openLocalReview(in: task, context: context)
        return TabTaskResult(tabID: tab.id, taskID: task.id)
    }
}
#endif
