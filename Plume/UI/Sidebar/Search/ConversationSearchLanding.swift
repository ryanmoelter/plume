import SwiftData
import SwiftUI

/// Shows a search hit: its task, unarchived if need be, then its tab, then
/// the chat's find bar on the query at that message.
enum ConversationSearchLanding {
    static func open(
        _ hit: ConversationSearchHit,
        query: String,
        opening: ConversationSearchOpening,
        in context: ModelContext,
        openTaskTab: ((UUID, UUID) -> Void)?
    ) {
        let taskID = hit.taskID
        let descriptor = FetchDescriptor<WorkTask>(predicate: #Predicate { $0.id == taskID })
        guard let task = try? context.fetch(descriptor).first,
              let tab = task.liveTabs.first(where: { $0.id == hit.tabID })
        else { return }
        if task.isArchived {
            guard opening == .open else { return }
            TaskStore.unarchive(task)
        }
        openTaskTab?(task.id, tab.id)
        // A terminal-transport tab draws the CLI's own screen, with no find bar.
        guard tab.kind == .agent, tab.transport == .headless else { return }
        let find = ChatFindModel.forTab(tab.id)
        find.open(query: query, focusingMessageID: hit.messageID, takesFocus: false)
        // A chat that mounts for this claims its composer itself.
        if opening == .open { find.commands?.focusComposer() }
    }
}
