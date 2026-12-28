import Foundation
import Observation

/// A subagent uses a tab's launch settings and session ID. Assigning its
/// task relationship would also insert it into the task's persistent tabs.
@MainActor @Observable
final class PlumeSubagentStore {
    static let shared = PlumeSubagentStore()

    private struct Entry {
        let parent: TaskTab
        let child: TaskTab
    }

    private var entries: [Entry] = []

    private init() {
        StatusEngine.shared.setTabStatusObserver("plume-subagents") { [weak self] _, id, _, _ in
            guard let self, let parent = self.entries.first(where: { $0.child.id == id })?.parent else { return }
            refreshActivity(of: parent)
        }
    }

    /// Codex can register an already working session without a status change.
    func didLaunch(_ child: TaskTab) {
        if let parent = parent(of: child) { refreshActivity(of: parent) }
    }

    private func refreshActivity(of parent: TaskTab) {
        let nativeWorking = switch parent.provider {
        case .claudeCode: TranscriptStore.shared.hasWorkingNativeSubagents(forTab: parent.id)
        case .codex: CodexSubagentStore.shared.hasWorkingNativeSubagents(forTab: parent.id)
        case .antigravity: AntigravitySubagentStore.shared.hasWorkingNativeSubagents(forTab: parent.id)
        }
        publishActivity(tabID: parent.id, nativeWorking: nativeWorking, statusEngine: .shared)
        SubagentCompletionTracker.shared.observe(
            PlumeSubagentPresentation.transcripts(for: parent.id), tabID: parent.id, source: .plume
        )
    }

    func publishActivity(tabID: UUID, nativeWorking: Bool, statusEngine: StatusEngine) {
        let working = nativeWorking || entries.contains {
            guard $0.parent.id == tabID else { return false }
            let status = statusEngine.agentStatus(forTab: $0.child.id)
            return status.isActive || status.wantsAttention
        }
        statusEngine.setSubagentActivity(tabID: tabID, working: working)
    }

    func add(to parent: TaskTab, provider: AgentProviderKind) -> TaskTab {
        let child = TaskTab(kind: .agent, orderIndex: 0)
        child.provider = provider
        child.transport = .headless
        child.parentTabID = parent.id
        entries.append(Entry(parent: parent, child: child))
        SubagentCompletionTracker.shared.observe([], tabID: parent.id, source: .plume)
        return child
    }

    func children(of parentID: UUID) -> [TaskTab] {
        entries.compactMap { $0.child.parentTabID == parentID ? $0.child : nil }
    }

    func child(id: UUID) -> TaskTab? {
        entries.first { $0.child.id == id }?.child
    }

    func parent(of child: TaskTab) -> TaskTab? {
        entries.first { $0.child === child }?.parent
    }

    func forget(_ child: TaskTab) {
        guard let index = entries.firstIndex(where: { $0.child === child }) else { return }
        let parent = entries.remove(at: index).parent
        TaskStore.forgetTab(child, capturingHistory: false)
        refreshActivity(of: parent)
    }
}

@MainActor
extension TaskTab {
    /// CLI commands and device leases belong to the visible tab hosting the agent.
    var cliTabID: UUID { PlumeSubagentStore.shared.parent(of: self)?.id ?? id }

    var isPlumeSubagent: Bool { PlumeSubagentStore.shared.parent(of: self) != nil }

    var isSessionOpen: Bool {
        isLive ? task?.isArchived == false : isPlumeSubagent
    }
}
