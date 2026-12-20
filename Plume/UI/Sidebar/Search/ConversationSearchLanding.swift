import SwiftData
import SwiftUI

/// Shows a search hit: its task, unarchived if need be, then its tab, then
/// the chat's find bar on the query at that message. A title match has no
/// message, so it opens no find bar.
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
        if let messageID = hit.messageID {
            find.open(query: query, focusingMessageID: messageID, takesFocus: false)
        }
        // A chat that mounts for this claims its composer itself.
        if opening == .open { find.commands?.focusComposer() }
    }

    static func origin(of selection: SidebarSelection?, in context: ModelContext) -> ConversationSearchOrigin {
        guard let taskID = selection?.taskID else { return ConversationSearchOrigin(selection: selection) }
        let descriptor = FetchDescriptor<WorkTask>(predicate: #Predicate { $0.id == taskID })
        return ConversationSearchOrigin(selection: selection, tabID: (try? context.fetch(descriptor).first)?.selectedTabID)
    }

    /// A task that has since gone, or a task with no tab, leaves the
    /// selection where it is.
    static func restore(
        _ origin: ConversationSearchOrigin,
        selection: Binding<SidebarSelection?>,
        openTaskTab: ((UUID, UUID) -> Void)?
    ) {
        switch origin.selection {
        case .task(let taskID):
            if let tabID = origin.tabID { openTaskTab?(taskID, tabID) }
        case .home, .reviews, .issues:
            selection.wrappedValue = origin.selection
        case nil:
            break
        }
    }
}
