import SwiftData
import SwiftUI

/// Opens a search hit: its task, unarchived if need be, then its tab, then
/// the chat's find bar on the query at that message.
enum ConversationSearchLanding {
    static func open(
        _ hit: ConversationSearchHit,
        query: String,
        in context: ModelContext,
        openTaskTab: ((UUID, UUID) -> Void)?
    ) {
        let taskID = hit.taskID
        let descriptor = FetchDescriptor<WorkTask>(predicate: #Predicate { $0.id == taskID })
        guard let task = try? context.fetch(descriptor).first,
              let tab = task.liveTabs.first(where: { $0.id == hit.tabID })
        else { return }
        if task.isArchived { TaskStore.unarchive(task) }
        openTaskTab?(task.id, tab.id)
        // A terminal-transport tab draws the CLI's own screen, with no find bar.
        guard tab.kind == .agent, tab.transport == .headless else { return }
        ChatFindModel.forTab(tab.id).open(query: query, focusingMessageID: hit.messageID)
    }
}
